--
--  Copyright (C) 2005-2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

with Ada.Characters.Handling;   use Ada.Characters.Handling;
with Ada.Command_Line;
with Ada.Containers.Hashed_Maps;
with Ada.Containers.Hashed_Sets;
with Ada.Directories;           use Ada.Directories;
with Ada.Environment_Variables; use Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.IO_Exceptions;
with Ada.Strings;               use Ada.Strings;
with Ada.Strings.Fixed;         use Ada.Strings.Fixed;
with Ada.Strings.Unbounded;     use Ada.Strings.Unbounded;
with Ada.Text_IO;               use Ada.Text_IO;

with DOM.Core;          use DOM.Core;
with DOM.Core.Elements; use DOM.Core.Elements;
with DOM.Core.Nodes;    use DOM.Core.Nodes;

with GNAT.Calendar.Time_IO; use GNAT.Calendar.Time_IO;
with GNAT.OS_Lib;           use GNAT.OS_Lib;
with GNAT.SHA256;

with GNATCOLL.OS.FS;
with GNATCOLL.VFS; use GNATCOLL.VFS;

with Lkql_Checker.Compiler;               use Lkql_Checker.Compiler;
with Lkql_Checker.Diagnostics.Exemptions;
use Lkql_Checker.Diagnostics.Exemptions;
with Lkql_Checker.File_Utilities;         use Lkql_Checker.File_Utilities;
with Lkql_Checker.Options;                use Lkql_Checker.Options;
with Lkql_Checker.Output;                 use Lkql_Checker.Output;
with Lkql_Checker.Rules;                  use Lkql_Checker.Rules;
with Lkql_Checker.Rules.Rule_Table;       use Lkql_Checker.Rules.Rule_Table;
with Lkql_Checker.Source_Table;           use Lkql_Checker.Source_Table;
with Lkql_Checker.String_Utilities;       use Lkql_Checker.String_Utilities;
with Lkql_Checker.XML;                    use Lkql_Checker.XML;

with Rule_Commands;

with SARIF.Types.Outputs;

with VSS.JSON.Push_Writers;
with VSS.JSON.Streams;
with VSS.Stream_Element_Vectors.Conversions;
with VSS.Strings.Conversions;
with VSS.Text_Streams.Memory_UTF8_Output;

package body Lkql_Checker.Diagnostics.Report is

   --  Rename Lkql_Checker.Output.Report to avoid name collision with this
   --  package.
   procedure Text_Report (Message : String; Indent_Level : Natural := 0)
   renames Lkql_Checker.Output.Report;

   ------------------------------------------
   -- Local routines for report generation --
   ------------------------------------------

   Rule_List_File_Name_Str           : constant String := "-rule-list";
   Source_List_File_Name_Str         : constant String := "-source-list";
   Ignored_Source_List_File_Name_Str : constant String :=
     "-ignored-source-list";

   function Auxiliary_List_File_Name (S : String) return String;
   --  Should be used for getting the names of auxiliary files needed
   --  for GNATcheck report (list of processed sources, list of applied
   --  rules, list of ignored sources). Parameter specifies a substring
   --  to be included into the report file name to get the name of the
   --  auxiliary file.

   procedure Copy_User_Info;
   --  Copies into the report file the text from user-provided file.

   function Auxiliary_List_File_Path (Suffix : String) return String
   is (Containing_Directory
         (if Tool_Args.Text_Report_Enabled
          then Tool_Args.Text_Report_File_Path
          else Tool_Args.XML_Report_File_Path)
       & Directory_Separator
       & Auxiliary_List_File_Name (Suffix));
   --  Locate an auxiliary file beside the report that determines its name.

   function Active_Rules_File_Name return String
   is (if not Individual_Rules_Set
         and then Legacy_Rule_File_Name /= Null_Unbounded_String
       then To_String (Legacy_Rule_File_Name)
       else Auxiliary_List_File_Name (Rule_List_File_Name_Str));
   --  Return the original rule file name or the generated rule list name.

   procedure Create_Active_Rules_File;
   --  Create the auxiliary rule list unless an existing rule file is used.

   procedure Create_Source_List_File (Ignored : Boolean := False);
   --  Create the auxiliary list of processed or ignored sources.

   procedure Print_Argument_Files_Summary
     (Checked_Sources                  : Natural;
      Unverified_Sources               : Natural;
      Fully_Compliant_Sources          : Natural;
      Sources_With_Violations          : Natural;
      Sources_With_Exempted_Violations : Natural;
      Ignored_Sources                  : Natural);
   --  Prints the total numbers of: all the argument files,
   --  non-compilable files, files with no violations, files with
   --  violations, files with exempted violations only.

   type Diagnostic_Kind_Filter is array (Diagnostic_Kind) of Boolean;
   --  An array type used to filter diagnostics following their kind.

   procedure Print_Diagnostics
     (Collector                      : in out Diagnostic_Collector;
      Filter                         : Diagnostic_Kind_Filter;
      Print_Only_Exempted_Violations : Boolean := False);
   --  Iterates through all the diagnostics and prints into the report
   --  file those of them for which match the provided filter.
   --  Print_Only_Exempted_Violations controls whether exempted or
   --  non-exempted rule violations are printed.

   function Get_Command_Line return String;
   --  Get the command line that has been used to spawn the process.

   procedure Print_Command_Line (XML : Boolean := False);
   --  Prints the command line used to run this Lkql_Checker instance.
   --  In case it has been called from the GNAT driver, prints the call
   --  to the GNAT driver, but not the call generated by the GNAT
   --  driver. If XML is ON, prints the output into XML output file,
   --  otherwise in the text output file.

   procedure Print_Runtime (XML : Boolean := False);
   --  Prints the runtime version used for the checker call. It is
   --  either the parameter of --RTS option used for the (actual)
   --  checker call or the "<default>" string if --RTS parameter is
   --  not specified. If XML is ON, prints the output into XML output
   --  file, otherwise - in the text output file.

   procedure Print_Violation_Summary;
   --  Prints the total numbers of: non-exempted violations, exempted
   --  violations, exemption warnings and compiler errors.

   function Strip_Tag (Diag : String) return String;
   --  Strip trailing GNAT tag following the format " [-gnat<x>]", if
   --  any

   function Image (Self : Diagnostic) return String;
   --  Returns a text image of a diagnostic for text report output

   function Compute_Statistics
     (Collector : in out Diagnostic_Collector) return Statistics;
   --  Computes the number of violations and diagnostics of different
   --  kinds. Results are stored in the corresponding counters in the
   --  package spec. Also computes and returns file statistics.

   ------------------------------
   -- Auxiliary_List_File_Name --
   ------------------------------

   function Auxiliary_List_File_Name (S : String) return String is
      Prj_Out_File   : constant String :=
        (if Tool_Args.Text_Report_Enabled
         then Simple_Name (Tool_Args.Text_Report_File_Path)
         else Simple_Name (Tool_Args.XML_Report_File_Path));
      Prj_Out_First  : constant Natural := Prj_Out_File'First;
      Prj_Out_Last   : constant Natural := Prj_Out_File'Last;
      Prj_Out_Dot    : Natural := Index (Prj_Out_File, ".", Backward);
      Prj_Out_Suffix : constant String :=
        (if Prj_Out_Dot = 0
         then ""
         else Prj_Out_File (Prj_Out_Dot .. Prj_Out_Last));

      Suff_Start : Natural;
      Suff_End   : Natural;

   begin
      if Prj_Out_Dot = 0 then
         Prj_Out_Dot := Prj_Out_Last;
      else
         Prj_Out_Dot := Prj_Out_Dot - 1;
      end if;

      if GPR_Args.Aggregated_Project then
         --  in case of aggregated project we have to move the index
         --  in the Prj_Out_File after S. That is, we do not need
         --  <checker_mode>_1-source-list.out, we need
         --  <checker_mode>-source-list_1.out for the sake of upward
         --  compatibility.

         Suff_Start :=
           Index (Prj_Out_File (Prj_Out_First .. Prj_Out_Dot), "_", Backward);
         Suff_End := Prj_Out_Dot;

         return
           Prj_Out_File (Prj_Out_First .. Suff_Start - 1)
           & S
           & Prj_Out_File (Suff_Start .. Suff_End)
           & Prj_Out_Suffix;
      else

         return
           Prj_Out_File (Prj_Out_First .. Prj_Out_Dot) & S & Prj_Out_Suffix;
      end if;
   end Auxiliary_List_File_Name;

   ------------------------
   -- Compute_Statistics --
   ------------------------

   function Compute_Statistics
     (Collector : in out Diagnostic_Collector) return Statistics
   is
      Stats : Statistics;

      type Violations_Detected is record
         Exempted_Violations_Detected     : Boolean := False;
         Non_Exempted_Violations_Detected : Boolean := False;
      end record;

      File_Counter :
        array (First_SF_Id .. Last_Argument_Source) of Violations_Detected :=
          [others => (False, False)];

      procedure Count_Diagnostics (Position : Error_Messages_Storage.Cursor);

      procedure Count_Diagnostics (Position : Error_Messages_Storage.Cursor) is
         SF : constant SF_Id := Error_Messages_Storage.Element (Position).SF;
      begin
         if not Is_Argument_Source (SF) then
            --  All the statistics is collected for argument files only
            return;
         end if;

         case Error_Messages_Storage.Element (Position).Kind is
            when Rule_Violation    =>
               if Error_Messages_Storage.Element (Position).Justification
                 = Null_Unbounded_String
               then
                  Detected_Non_Exempted_Violations := @ + 1;
                  File_Counter (SF).Non_Exempted_Violations_Detected := True;
               else
                  Detected_Exempted_Violations := @ + 1;
                  File_Counter (SF).Exempted_Violations_Detected := True;
               end if;

            when Exemption_Warning =>
               Detected_Exemption_Warning := @ + 1;

            when Compiler_Error    =>
               Detected_Compiler_Error := @ + 1;

            when Internal_Error    =>
               Detected_Internal_Error := @ + 1;
         end case;
      end Count_Diagnostics;

   begin
      Collector.All_Error_Messages.Iterate (Count_Diagnostics'Access);

      for SF in First_SF_Id .. Last_Argument_Source loop
         if Source_Status (SF) in Not_A_Legal_Source | Error_Detected then
            Stats.Unverified_Sources := @ + 1;
         else
            Stats.Checked_Sources := @ + 1;

            if File_Counter (SF).Non_Exempted_Violations_Detected then
               Stats.Sources_With_Violations := @ + 1;
            elsif File_Counter (SF).Exempted_Violations_Detected then
               Stats.Sources_With_Exempted_Violations := @ + 1;
            elsif Source_Status (SF) = Processed then
               Stats.Fully_Compliant_Sources := @ + 1;
            end if;
         end if;
      end loop;

      Stats.Ignored_Sources := Exempted_Sources;

      return Stats;
   end Compute_Statistics;

   --------------------
   -- Copy_User_Info --
   --------------------

   procedure Copy_User_Info is
      Max_Line_Len : constant Positive := 1024;
      Line_Buf     : String (1 .. Max_Line_Len);
      Line_Len     : Natural;
      User_File    : Ada.Text_IO.File_Type;
   begin
      Open
        (File => User_File,
         Mode => In_File,
         Name => User_Info_File_Full_Path.all);

      loop
         exit when End_Of_File (User_File);

         Get_Line (File => User_File, Item => Line_Buf, Last => Line_Len);

         if Tool_Args.Text_Report_Enabled then
            Text_Report (Line_Buf (1 .. Line_Len));
         end if;
      end loop;

      Close (User_File);
   exception
      when E : others =>

         Report_EOL;
         Text_Report
           ("cannot successfully copy information from " & User_Info_File.all);

         if Is_Open (User_File) then
            Close (User_File);
         end if;

         Error
           ("cannot copy information from "
            & User_Info_File.all
            & " into report file");

         Print (Ada.Exceptions.Exception_Information (E));
   end Copy_User_Info;

   -----------------------------------
   -- Generate_Qualification_Report --
   -----------------------------------

   procedure Generate_Qualification_Report
     (Collector : in out Diagnostic_Collector; Stats : Statistics) is
   begin
      if not Tool_Args.Text_Report_Enabled then
         return;
      end if;

      --  Full reports start with run metadata, references to the auxiliary
      --  files already created, and source and diagnostic summaries.

      if not Tool_Args.Short_Report then
         Print_Report_Header;
         Report_No_EOL ("coding standard   : ");
         Text_Report (Active_Rules_File_Name);
         Report_No_EOL ("list of sources   : ");
         Text_Report (Auxiliary_List_File_Name (Source_List_File_Name_Str));
         Report_EOL;

         if Stats.Ignored_Sources > 0 then
            Report_No_EOL ("list of ignored sources   : ");
            Text_Report
              (Auxiliary_List_File_Name (Ignored_Source_List_File_Name_Str));
            Report_EOL;
         end if;

         Print_Argument_Files_Summary
           (Stats.Checked_Sources,
            Stats.Unverified_Sources,
            Stats.Fully_Compliant_Sources,
            Stats.Sources_With_Violations,
            Stats.Sources_With_Exempted_Violations,
            Stats.Ignored_Sources);
         Report_EOL;
         Print_Violation_Summary;
         Report_EOL;
         Text_Report ("2. Exempted Coding Standard Violations");
         Report_EOL;
      end if;

      --  Keep exempted violations separate from the remaining diagnostics,
      --  with their justifications printed beside each violation.

      if Detected_Exempted_Violations > 0 then
         Print_Diagnostics
           (Collector,
            Filter                         =>
              [Rule_Violation => True, others => False],
            Print_Only_Exempted_Violations => True);
      else
         Text_Report ("no exempted violations detected", 1);
      end if;

      --  Emit the remaining categories in qualification-report order. Short
      --  reports omit section headings but retain diagnostics and messages
      --  identifying empty categories.

      if not Tool_Args.Short_Report then
         Report_EOL;
         Text_Report ("3. Non-exempted Coding Standard Violations");
         Report_EOL;
      end if;

      if Detected_Non_Exempted_Violations > 0 then
         Print_Diagnostics
           (Collector, Filter => [Rule_Violation => True, others => False]);
      else
         Text_Report ("no non-exempted violations detected", 1);
      end if;

      if not Tool_Args.Short_Report then
         Report_EOL;
         Text_Report ("4. Rule exemption problems");
         Report_EOL;
      end if;

      if Detected_Exemption_Warning > 0 then
         Print_Diagnostics
           (Collector, Filter => [Exemption_Warning => True, others => False]);
      else
         Text_Report ("no rule exemption problems detected", 1);
      end if;

      if not Tool_Args.Short_Report then
         Report_EOL;
         Text_Report ("5. Language violations");
         Report_EOL;
      end if;

      if Detected_Compiler_Error > 0 then
         Print_Diagnostics
           (Collector, Filter => [Compiler_Error => True, others => False]);
      else
         Text_Report ("no language violations detected", 1);
      end if;

      if not Tool_Args.Short_Report then
         Report_EOL;
         Text_Report ("6. Gnatcheck internal errors");
         Report_EOL;
      end if;

      if Detected_Internal_Error > 0 then
         Print_Diagnostics
           (Collector, Filter => [Internal_Error => True, others => False]);
      else
         Text_Report ("no internal error detected", 1);
      end if;

      --  Append user-supplied text only to full reports. Short reports end
      --  after the diagnostic categories.

      if not Tool_Args.Short_Report then
         Report_EOL;

         if User_Info_File /= null then
            Text_Report ("7. Additional Information");
            Report_EOL;
            Copy_User_Info;
            Report_EOL;
         end if;
      end if;
   end Generate_Qualification_Report;

   -----------
   -- Image --
   -----------

   function Image (Self : Diagnostic) return String is
      function Image (Sloc : Source_Location) return String;
      --  Custom image function for Langkit source locations, that
      --  will add a leading 0 for columns under 10.

      -----------
      -- Image --
      -----------

      function Image (Sloc : Source_Location) return String is
         Column_Str : constant String :=
           (if Sloc.Column >= 10 then "" else "0")
           & Ada.Strings.Fixed.Trim (Column_Number'Image (Sloc.Column), Left);
      begin
         return
           (Ada.Strings.Fixed.Trim (Line_Number'Image (Sloc.Line), Left)
            & ':'
            & Column_Str);
      end Image;

      Tag_String : constant String :=
        (case Self.Kind is
           when Rule_Violation    =>
             (if Self.Justification /= Null_Unbounded_String
              then "rule violation (exempted): "
              else "rule violation: "),
           when Exemption_Warning => "warning: ",
           when others            => "");
   begin
      return
        To_String (Self.File)
        & ":"
        & Image (Self.Sloc)
        & ": "
        & Tag_String
        & To_String (Self.Annotated_Message);
   end Image;

   ---------------------
   -- Prepare_Reports --
   ---------------------

   function Prepare_Reports
     (Collector : in out Diagnostic_Collector) return Statistics is
   begin
      Process_Postponed_Exemptions (Collector);
      return Compute_Statistics (Collector);
   end Prepare_Reports;

   -----------------------------------
   -- Create_Auxiliary_Report_Files --
   -----------------------------------

   procedure Create_Auxiliary_Report_Files (Stats : Statistics) is
   begin
      if not Tool_Args.Short_Report then
         Create_Active_Rules_File;
         Create_Source_List_File;

         if Stats.Ignored_Sources > 0 then
            Create_Source_List_File (Ignored => True);
         end if;
      end if;
   end Create_Auxiliary_Report_Files;

   ------------------------------
   -- Create_Active_Rules_File --
   ------------------------------

   procedure Create_Active_Rules_File is
      File : File_Type;
   begin
      if not Individual_Rules_Set
        and then Legacy_Rule_File_Name /= Null_Unbounded_String
      then
         return;
      end if;

      Create
        (File, Out_File, Auxiliary_List_File_Path (Rule_List_File_Name_Str));

      for Instance of All_Rule_Instances loop
         Print_Rule_Instance_To_File (Instance.all, File);
         New_Line (File);
      end loop;

      if Use_gnaty_Option then
         New_Line (File);
         Put_Line (File, "-- Compiler style checks:");
         Put (File, "+RStyle_Checks : ");
         Put_Line (File, Get_Specified_Style_Option);
      end if;

      if Use_gnatw_Option then
         New_Line (File);
         Put_Line (File, "--  Compiler warnings:");
         Put (File, "+RWarnings : ");
         Put_Line (File, Get_Specified_Warning_Option);
      end if;

      if Check_Restrictions then
         New_Line (File);
         Put_Line (File, "--  Compiler restrictions:");
         Print_Active_Restrictions_To_File (File);
      end if;

      Close (File);
   exception
      when others =>
         if Is_Open (File) then
            Close (File);
         end if;
         raise;
   end Create_Active_Rules_File;

   -----------------------------
   -- Create_Source_List_File --
   -----------------------------

   procedure Create_Source_List_File (Ignored : Boolean := False) is
      File : File_Type;
   begin
      Create
        (File,
         Out_File,
         Auxiliary_List_File_Path
           (if Ignored
            then Ignored_Source_List_File_Name_Str
            else Source_List_File_Name_Str));

      for SF in First_SF_Id .. Last_Argument_Source loop
         if (Source_Info (SF) = Ignore_Unit) = Ignored then
            Put_Line (File, Short_Source_Name (SF));
         end if;
      end loop;

      Close (File);
   exception
      when others =>
         if Is_Open (File) then
            Close (File);
         end if;
         raise;
   end Create_Source_List_File;

   ----------------------------------
   -- Print_Argument_Files_Summary --
   ----------------------------------

   procedure Print_Argument_Files_Summary
     (Checked_Sources                  : Natural;
      Unverified_Sources               : Natural;
      Fully_Compliant_Sources          : Natural;
      Sources_With_Violations          : Natural;
      Sources_With_Exempted_Violations : Natural;
      Ignored_Sources                  : Natural) is
   begin

      if Tool_Args.Text_Report_Enabled then
         Text_Report ("1. Summary");
         Report_EOL;

         Text_Report
           ("fully compliant sources               :"
            & Fully_Compliant_Sources'Img,
            1);
         Text_Report
           ("sources with exempted violations only :"
            & Sources_With_Exempted_Violations'Img,
            1);
         Text_Report
           ("sources with non-exempted violations  :"
            & Sources_With_Violations'Img,
            1);
         Text_Report
           ("unverified sources                    :" & Unverified_Sources'Img,
            1);
         Text_Report
           ("total sources                         :"
            & Last_Argument_Source'Img,
            1);
         Text_Report
           ("ignored sources                       :" & Ignored_Sources'Img,
            1);
      end if;

      pragma
        Assert
          (Checked_Sources
             = Fully_Compliant_Sources
               + Sources_With_Violations
               + Sources_With_Exempted_Violations
               + Ignored_Sources);
      pragma
        Assert
          (Natural (Last_Argument_Source)
             = Checked_Sources + Unverified_Sources);
   end Print_Argument_Files_Summary;

   ----------------------
   -- Get_Command_Line --
   ----------------------

   function Get_Command_Line return String is
      Res : Unbounded_String :=
        To_Unbounded_String (Ada.Command_Line.Command_Name);
   begin
      for Arg in 1 .. Ada.Command_Line.Argument_Count loop
         Append (Res, " " & Ada.Command_Line.Argument (Arg));
      end loop;
      return To_String (Res);
   end Get_Command_Line;

   ------------------------
   -- Print_Command_Line --
   ------------------------

   procedure Print_Command_Line (XML : Boolean := False) is
   begin
      if XML then
         XML_Report_No_EOL (Get_Command_Line);
      else
         Text_Report (Get_Command_Line);
      end if;
   end Print_Command_Line;

   -----------------------
   -- Print_Diagnostics --
   -----------------------

   procedure Print_Diagnostics
     (Collector                      : in out Diagnostic_Collector;
      Filter                         : Diagnostic_Kind_Filter;
      Print_Only_Exempted_Violations : Boolean := False)
   is

      procedure Print_Specified_Diagnostics
        (Position : Error_Messages_Storage.Cursor);
      --  Print the given message if relevant.
      --  Iterator for Error_Messages_Storage

      ---------------------------------
      -- Print_Specified_Diagnostics --
      ---------------------------------

      procedure Print_Specified_Diagnostics
        (Position : Error_Messages_Storage.Cursor)
      is
         Diag : constant Diagnostic :=
           Error_Messages_Storage.Element (Position);
      begin
         if Filter (Diag.Kind) then
            if Diag.Kind = Rule_Violation
              and then Print_Only_Exempted_Violations
                       = (Diag.Justification = Null_Unbounded_String)
            then
               return;
            end if;

            if Tool_Args.Text_Report_Enabled then
               Text_Report (Strip_Tag (Image (Diag)));

               if Diag.Justification /= Null_Unbounded_String then
                  Text_Report ("(" & To_String (Diag.Justification) & ")", 1);
               end if;
            end if;
         end if;
      end Print_Specified_Diagnostics;

   begin
      Collector.All_Error_Messages.Iterate
        (Print_Specified_Diagnostics'Access);
   end Print_Diagnostics;

   ---------------------------
   -- Print_Out_Diagnostics --
   ---------------------------

   procedure Print_Out_Diagnostics (Collector : in out Diagnostic_Collector) is
      Max_Diagnostics : constant Natural :=
        (if Mode = Gnatkp_Mode then 0 else Tool_Args.Max_Diagnostics.Get);
      Count           : Natural := 0;
      Warning_Emitted : Boolean := False;

      procedure Print_One_Diagnostic
        (Position : Error_Messages_Storage.Cursor);

      procedure Print_One_Diagnostic (Position : Error_Messages_Storage.Cursor)
      is
         Diag : constant Diagnostic :=
           Error_Messages_Storage.Element (Position);
      begin
         --  Check if the diagnostic is exempted
         if Diag.Justification /= Null_Unbounded_String then
            return;
         end if;

         --  Then check if the diagnostic limit has been reached
         if Max_Diagnostics /= 0 and then Count >= Max_Diagnostics then
            if not Warning_Emitted then
               Info
                 ("maximum diagnostics reached, see the report file for full "
                  & "details");
               Warning_Emitted := True;
            end if;
            return;
         end if;

         --  Finally print the diagnostic
         Print (Strip_Tag (Image (Diag)));
         Count := Count + 1;
      end Print_One_Diagnostic;

   begin
      Collector.All_Error_Messages.Iterate (Print_One_Diagnostic'Access);
   end Print_Out_Diagnostics;

   -------------------------
   -- Print_Report_Header --
   -------------------------

   procedure Print_Report_Header (XML : Boolean := False) is
      Time_Of_Check  : constant Time := Clock;
      Month_Of_Check : constant Month_Number := Month (Time_Of_Check);
      Day_Of_Check   : constant Day_Number := Day (Time_Of_Check);
      Sec_Of_Check   : constant Day_Duration := Seconds (Time_Of_Check);

      Sec_Of_Day      : Integer := Integer (Sec_Of_Check);
      Hour_Of_Check   : Integer range 0 .. 23;
      Minute_Of_Check : Integer range 0 .. 59;
      Seconds_In_Hour : constant Integer := 60 * 60;

   begin
      if Sec_Of_Day = 86400 then
         --  This happens when Sec_Of_Check is very close to the end
         --  of the day (it is in 86399.5 .. 86400.0). We treat this
         --  situation as the last second of this day - 23:59:59, but
         --  not as the first second of the next day - 00:00:00, so
         Sec_Of_Day := @ - 1;
      end if;

      Hour_Of_Check := Sec_Of_Day / Seconds_In_Hour;
      Minute_Of_Check := (Sec_Of_Day rem Seconds_In_Hour) / 60;

      if Tool_Args.Text_Report_Enabled then
         Text_Report ("GNATCheck report");
         Report_EOL;

         Report_No_EOL ("date              : ");
         Report_No_EOL (Trim (Year (Time_Of_Check)'Img, Left) & '-');

         if Month_Of_Check < 10 then
            Report_No_EOL ("0");
         end if;

         Report_No_EOL (Trim (Month_Of_Check'Img, Left) & '-');

         if Day_Of_Check < 10 then
            Report_No_EOL ("0");
         end if;

         Report_No_EOL (Trim (Day_Of_Check'Img, Left) & ' ');

         if Hour_Of_Check < 10 then
            Report_No_EOL ("0");
         end if;

         Report_No_EOL (Trim (Hour_Of_Check'Img, Left) & ':');

         if Minute_Of_Check < 10 then
            Report_No_EOL ("0");
         end if;

         Text_Report (Trim (Minute_Of_Check'Img, Left));

         Text_Report
           (Lkql_Checker_Mode_Image & " version : " & Version_String);

         Report_No_EOL ("command line      : ");
         Print_Command_Line;

         Report_No_EOL ("runtime           : ");
         Print_Runtime;
      end if;

      if XML and then Tool_Args.XML_Report_Enabled then
         XML_Report_No_EOL
           ("<date>" & Trim (Year (Time_Of_Check)'Img, Left) & '-',
            Indent_Level => 1);
         XML_Report_No_EOL (if Month_Of_Check < 10 then "0" else "");
         XML_Report_No_EOL (Trim (Month_Of_Check'Img, Left) & '-');
         XML_Report_No_EOL (if Day_Of_Check < 10 then "0" else "");
         XML_Report_No_EOL (Trim (Day_Of_Check'Img, Left) & ' ');
         XML_Report_No_EOL (if Hour_Of_Check < 10 then "0" else "");
         XML_Report_No_EOL (Trim (Hour_Of_Check'Img, Left) & ':');
         XML_Report_No_EOL (if Minute_Of_Check < 10 then "0" else "");
         XML_Report (Trim (Minute_Of_Check'Img, Left) & "</date>");

         XML_Report
           ("<version>gnatcheck " & Version_String & "</version>",
            Indent_Level => 1);

         XML_Report_No_EOL ("<command-line>", Indent_Level => 1);
         Print_Command_Line (XML => True);
         XML_Report ("</command-line>");

         XML_Report_No_EOL ("<runtime>", Indent_Level => 1);
         Print_Runtime (XML => True);
         XML_Report ("</runtime>");
      end if;
   end Print_Report_Header;

   -------------------
   -- Print_Runtime --
   -------------------

   procedure Print_Runtime (XML : Boolean := False) is
   begin
      if Checker_Prj.Ada_Runtime /= "" then
         if XML then
            XML_Report (Checker_Prj.Ada_Runtime);
         else
            Text_Report (Checker_Prj.Ada_Runtime);
         end if;
      else
         if XML then
            XML_Report_No_EOL ("default");
         else
            Text_Report ("<default>");
         end if;
      end if;
   end Print_Runtime;

   -----------------------------
   -- Print_Violation_Summary --
   -----------------------------

   procedure Print_Violation_Summary is
   begin
      if Tool_Args.Text_Report_Enabled then
         Text_Report
           ("non-exempted violations               :"
            & Detected_Non_Exempted_Violations'Img,
            1);
         Text_Report
           ("rule exemption warnings               :"
            & Detected_Exemption_Warning'Img,
            1);
         Text_Report
           ("compilation errors                    :"
            & Detected_Compiler_Error'Img,
            1);
         Text_Report
           ("exempted violations                   :"
            & Detected_Exempted_Violations'Img,
            1);
         Text_Report
           ("internal errors                       :"
            & Detected_Internal_Error'Img,
            1);
      end if;
   end Print_Violation_Summary;

   ---------------------------
   -- Process_User_Filename --
   ---------------------------

   procedure Process_User_Filename (Fname : String) is
   begin
      if Is_Regular_File (Fname) then
         User_Info_File := new String'(Fname);
         User_Info_File_Full_Path :=
           new String'(Normalize_Pathname (Fname, Resolve_Links => False));
      else
         Error (Fname & " not found, --include-file option ignored");
      end if;
   end Process_User_Filename;

   ---------------
   -- Strip_Tag --
   ---------------

   function Strip_Tag (Diag : String) return String is
      Idx : constant Natural := Index (Diag, " [-gnat");
   begin
      return (if Idx = 0 then Diag else Diag (Diag'First .. Idx - 1));
   end Strip_Tag;

   -------------------------
   -- Generate_XML_Report --
   -------------------------

   procedure Generate_XML_Report
     (Collector   : in out Diagnostic_Collector;
      Stats       : Statistics;
      Output_File : String)
   is
      Implementation : DOM_Implementation;
      Doc            : Document := Create_Document (Implementation);
      Root           : constant Node := Add_Element (Doc, "gnatcheck-report");
      Diagnostics    : Node;

      procedure Append_Coding_Standard;
      --  Append enabled rule instances and compiler checks to ``Root``.

      procedure Append_Sources (Ignored : Boolean := False);
      --  Append ignored sources when ``Ignored`` is True, processed sources
      --  otherwise.

      procedure Append_Summary;
      --  Append source information and diagnostic counts to ``Root``.

      procedure Append_Diagnostic (Diag : Diagnostic);
      --  Append ``Diag`` to ``Diagnostics`` XML node using the existing report
      --  fields.

      procedure Append_Diagnostics
        (Kind : Diagnostic_Kind; Exempted : Boolean; Empty_Message : String);
      --  Append diagnostics of ``Kind`` from ``Collector`` to the
      --  ``Diagnostics`` XML element.
      --
      --  For ``Rule_Violation``, ``Exempted`` selects violations with a
      --  justification when True, and violations without one when False.
      --
      --  ``Exempted`` is ignored for other diagnostic kinds.
      --
      --  If no matching diagnostic is appended, append ``Empty_Message`` as
      --  text in full reports. Short reports omit this message.

      procedure Append_Additional_Info;
      --  Read the included file as plain text without limiting line length.

      ----------------------------
      -- Append_Coding_Standard --
      ----------------------------

      procedure Append_Coding_Standard is
         Standard : constant Node := Add_Element (Root, "coding-standard");

         procedure Append_Compiler_Rule (Name, Parameter : String);
         --  Append a compiler rule with one parameter to ``Standard``.

         --------------------------
         -- Append_Compiler_Rule --
         --------------------------

         procedure Append_Compiler_Rule (Name, Parameter : String) is
            Rule : constant Node := Add_Element (Standard, "rule");
         begin
            Set_Attribute (Rule, "id", Name);
            Add_Element (Rule, "parameter", Parameter);
         end Append_Compiler_Rule;
      begin
         Set_Attribute (Standard, "from-file", Active_Rules_File_Name);

         for Instance of All_Rule_Instances loop
            Append_XML_Rule (Instance.all, Standard);
         end loop;

         if Use_gnaty_Option then
            Append_Compiler_Rule ("Style_Checks", Get_Specified_Style_Option);
         end if;

         if Use_gnatw_Option then
            Append_Compiler_Rule ("Warnings", Get_Specified_Warning_Option);
         end if;

         if Check_Restrictions then
            Append_XML_Restrictions (Standard);
         end if;
      end Append_Coding_Standard;

      --------------------
      -- Append_Sources --
      --------------------

      procedure Append_Sources (Ignored : Boolean := False) is
         Sources : constant Node :=
           Add_Element
             (Root, (if Ignored then "ignored-sources" else "sources"));
      begin
         Set_Attribute
           (Sources,
            "from-file",
            Auxiliary_List_File_Name
              (if Ignored
               then Ignored_Source_List_File_Name_Str
               else Source_List_File_Name_Str));

         for SF in First_SF_Id .. Last_Argument_Source loop
            if (Source_Info (SF) = Ignore_Unit) = Ignored then
               Add_Element (Sources, "source", Source_Name (SF));
            end if;
         end loop;
      end Append_Sources;

      --------------------
      -- Append_Summary --
      --------------------

      procedure Append_Summary is
         Summary : constant Node := Add_Element (Root, "summary");

         procedure Add_Count (Name : String; Value : Natural);
         --  Append ``Value`` as a decimal count in a ``Name`` element.

         ---------------
         -- Add_Count --
         ---------------

         procedure Add_Count (Name : String; Value : Natural) is
         begin
            Add_Element (Summary, Name, Image (Value));
         end Add_Count;
      begin
         Add_Count ("fully-compliant-sources", Stats.Fully_Compliant_Sources);
         Add_Count
           ("sources-with-exempted-violations-only",
            Stats.Sources_With_Exempted_Violations);
         Add_Count
           ("sources-with-non-exempted-violations",
            Stats.Sources_With_Violations);
         Add_Count ("unverified-sources", Stats.Unverified_Sources);
         Add_Count ("total-sources", Natural (Last_Argument_Source));
         Add_Count
           ("non-exempted-violations", Detected_Non_Exempted_Violations);
         Add_Count ("rule-exemption-warnings", Detected_Exemption_Warning);
         Add_Count ("compilation-errors", Detected_Compiler_Error);
         Add_Count ("exempted-violations", Detected_Exempted_Violations);
         Add_Count ("gnatcheck-errors", Detected_Internal_Error);
      end Append_Summary;

      -----------------------
      -- Append_Diagnostic --
      -----------------------

      procedure Append_Diagnostic (Diag : Diagnostic) is
         Exempted : constant Boolean :=
           Diag.Kind = Rule_Violation
           and then Diag.Justification /= Null_Unbounded_String;
         Item     : constant Node :=
           Add_Element
             (Diagnostics,
              (case Diag.Kind is
                 when Exemption_Warning => "exemption-problem",
                 when Compiler_Error    => "compiler-error",
                 when Internal_Error    => "internal-error",
                 when Rule_Violation    =>
                   (if Exempted then "exempted-violation" else "violation")));
         Message  : constant String :=
           Strip_Tag (To_String (Diag.Annotated_Message));
         First    : Natural := Message'First;
      begin
         Set_Attribute (Item, "file", To_String (Diag.File));
         Set_Attribute (Item, "line", Trim (Diag.Sloc.Line'Image, Left));
         Set_Attribute (Item, "column", Trim (Diag.Sloc.Column'Image, Left));

         if Diag.Kind = Rule_Violation then
            Set_Attribute (Item, "rule-id", Rule_Name (Diag.Rule));
         end if;

         --  Compiler messages already carry an error prefix in their text.
         if Diag.Kind = Compiler_Error then
            First := Index (Message, "error: ");
            First := (if First = 0 then Message'First else First + 7);
         end if;

         Add_Element (Item, "message", Message (First .. Message'Last));

         if Exempted then
            Add_Element
              (Item, "justification", To_String (Diag.Justification));
         end if;
      end Append_Diagnostic;

      ------------------------
      -- Append_Diagnostics --
      ------------------------

      procedure Append_Diagnostics
        (Kind : Diagnostic_Kind; Exempted : Boolean; Empty_Message : String)
      is
         Diagnostic_Added : Boolean := False;
      begin
         for Diag of Collector.All_Error_Messages loop
            if Diag.Kind = Kind
              and then (Kind /= Rule_Violation
                        or else Exempted
                                = (Diag.Justification
                                   /= Null_Unbounded_String))
            then
               Append_Diagnostic (Diag);
               Diagnostic_Added := True;
            end if;
         end loop;

         if not Diagnostic_Added and then not Tool_Args.Short_Report then
            Add_Text (Diagnostics, Empty_Message & ASCII.LF);
         end if;
      end Append_Diagnostics;

      ----------------------------
      -- Append_Additional_Info --
      ----------------------------

      procedure Append_Additional_Info is
         package FS renames GNATCOLL.OS.FS;
         use type FS.File_Descriptor;

         File    : FS.File_Descriptor := FS.Invalid_FD;
         Content : Unbounded_String;
      begin
         File := FS.Open (User_Info_File_Full_Path.all);
         if File = FS.Invalid_FD then
            raise Ada.IO_Exceptions.Name_Error;
         end if;

         Content := FS.Read (File);
         FS.Close (File);
         File := FS.Invalid_FD;
         Add_Element (Root, "additional-information", To_String (Content));
      exception
         when E : others =>
            if File /= FS.Invalid_FD then
               FS.Close (File);
            end if;
            Error
              ("cannot copy information from "
               & User_Info_File.all
               & " into report file");
            Print (Ada.Exceptions.Exception_Information (E));
      end Append_Additional_Info;
   begin
      --  Add the project file path in the XML report
      if Checker_Prj.Is_Specified then
         Set_Attribute
           (Root,
            "project",
            (if GPR_Args.Aggregated_Project
             then To_String (GPR_Args.Aggregate_Subproject.Get)
             else Checker_Prj.Source_Prj));
      end if;

      --  Add information about the run if the format is not short
      if not Tool_Args.Short_Report then
         Add_Element
           (Root,
            "date",
            GNAT.Calendar.Time_IO.Image (Clock, "%Y-%m-%d %H:%M"));
         Add_Element (Root, "version", "gnatcheck " & Version_String);
         Add_Element (Root, "command-line", Get_Command_Line);
         Add_Element
           (Root,
            "runtime",
            (if Checker_Prj.Ada_Runtime = ""
             then "default"
             else Checker_Prj.Ada_Runtime));
         Append_Coding_Standard;
         Append_Sources;
         if Stats.Ignored_Sources > 0 then
            Append_Sources (Ignored => True);
         end if;
         Append_Summary;
      end if;

      --  Short reports place diagnostics directly under the report root.
      Diagnostics :=
        (if Tool_Args.Short_Report
         then Root
         else Add_Element (Root, "violations"));

      --  Now, add all diagnostics
      Append_Diagnostics
        (Rule_Violation, True, "no exempted violations detected");
      Append_Diagnostics
        (Rule_Violation, False, "no non-exempted violations detected");
      Append_Diagnostics
        (Exemption_Warning, False, "no rule exemption problems detected");
      Append_Diagnostics
        (Compiler_Error, False, "no language violations detected");
      Append_Diagnostics (Internal_Error, False, "no internal error detected");

      if not Tool_Args.Short_Report and then User_Info_File /= null then
         Append_Additional_Info;
      end if;

      --  Merge adjacent status messages so their separating newlines survive
      --  the serializer's trimming of leading and trailing whitespace.
      Normalize (Doc);
      Lkql_Checker.XML.Write (Doc, Output_File);
      Free (Doc);
   exception
      when
        Ada.IO_Exceptions.Name_Error
        | Ada.IO_Exceptions.Use_Error
        | Ada.IO_Exceptions.Device_Error
      =>
         Free (Doc);
         Error ("cannot open the file: " & Output_File);
         raise Fatal_Error;
      when others =>
         Free (Doc);
         raise;
   end Generate_XML_Report;

   ---------------------------
   -- Generate_SARIF_Report --
   ---------------------------

   procedure Generate_SARIF_Report
     (Collector   : in out Diagnostic_Collector;
      Output_File : String;
      Start_Time  : Time;
      End_Time    : Time;
      Exit_Code   : Integer)
   is
      use VSS.Strings.Conversions;
      use VSS.JSON.Streams;

      package ST renames SARIF.Types;
      package SE renames SARIF.Types.Enum;

      --  Variables used to collect information
      Uri_Base_Dir         : constant Virtual_File :=
        Create_From_UTF8 (Checker_Prj.Get_Project_Dir);
      Uri_Base_Dir_Id      : constant String := "URI_BASE_DIR";
      Additional_Instances : Rule_Instance_Vector.Vector;
      Compiler_Rule_Ids    : constant array (1 .. 3) of Rule_Id :=
        (Restrictions_Id, Style_Checks_Id, Warnings_Id);

      type Base_Dir_Value is record
         Base_Dir : Virtual_File;
         Id       : Unbounded_String;
      end record;

      package Base_Dir_Maps is new
        Ada.Containers.Hashed_Maps
          (Key_Type        => Virtual_File,
           Element_Type    => Base_Dir_Value,
           Hash            => Full_Name_Hash,
           Equivalent_Keys => "=");

      package File_Sets is new
        Ada.Containers.Hashed_Sets
          (Element_Type        => Virtual_File,
           Hash                => Full_Name_Hash,
           Equivalent_Elements => "=",
           "="                 => "=");

      package Root_Groups_Maps is new
        Ada.Containers.Hashed_Maps
          (Key_Type        => Virtual_File,
           Element_Type    => File_Sets.Set,
           Hash            => Full_Name_Hash,
           Equivalent_Keys => "=",
           "="             => File_Sets."=");

      Base_Dir_Registry : Base_Dir_Maps.Map;
      --  Registry of URI bases, keyed by filesystem root. This supports
      --  analyzed sources spanning several filesystem roots (e.g. several
      --  drives on Windows), for which a single project-relative base URI
      --  is not enough.

      Root_Groups : Root_Groups_Maps.Map;
      --  Map grouping analyzed files by their root (e.g. driver letter on
      --  Windows).

      Root       : ST.Root;
      Driver     : ST.toolComponent;
      Run        : ST.run;
      Invocation : ST.invocation;

      -------------------
      -- Local helpers --
      -------------------

      function To_Uri (File_Path : String) return String;
      --  Turn the provided file path into an URI.

      function To_Uri (File_Path : String) return String is
         File_Unix_Path : constant String :=
           String (Unix_Style_Full_Name (Create_From_UTF8 (File_Path)));
      begin
         return
           "file://"
           & (if Has_Prefix (File_Unix_Path, "/") then "" else "/")
           & File_Unix_Path;
      end To_Uri;

      procedure Add_File_To_Root_Groups (File_Path : String);
      --  Add the provided file to the ``Root_Groups`` structure.

      procedure Add_File_To_Root_Groups (File_Path : String) is
         File : constant Virtual_File := Create_From_UTF8 (File_Path);
         Root : constant Virtual_File := Get_Root (File);
      begin
         if Root_Groups.Contains (Root) then
            Root_Groups (Root).Include (File);
         else
            Root_Groups.Insert (Root, [File]);
         end if;
      end Add_File_To_Root_Groups;

      function Make_Base_Dir_Id (Root : Virtual_File) return String;
      --  Create a unique SARIF ``uriBaseId`` for the given filesystem
      --  root, deriving a readable suffix from its name when possible,
      --  falling back to a sequential number otherwise.

      function Make_Base_Dir_Id (Root : Virtual_File) return String is
         Raw    : constant String := Root.Display_Full_Name;
         Suffix : Unbounded_String;

         function Candidate return Unbounded_String
         is (Uri_Base_Dir_Id & "_" & Suffix);

         function Is_Unique return Boolean
         is (for all E of Base_Dir_Registry => E.Id /= Candidate);
      begin
         for C of Raw loop
            if Is_Alphanumeric (C) then
               Append (Suffix, To_Upper (C));
            end if;
         end loop;

         --  Try to make a readable base directory id
         if Suffix /= Null_Unbounded_String then
            if Is_Unique then
               return To_String (Candidate);
            end if;
         end if;

         --  If we get here, this isn't possible to generate a readable base
         --  directory identifier. Use the counter.
         for I in Natural'First .. Natural'Last loop
            Set_Unbounded_String (Suffix, Trim (I'Image, Left));
            if Is_Unique then
               return To_String (Candidate);
            end if;
         end loop;

         raise Constraint_Error;
      end Make_Base_Dir_Id;

      function Get_Base_Dir (File_Path : String) return Base_Dir_Value
      is (Base_Dir_Maps.Element
            (Base_Dir_Registry.Find
               (Get_Root (Create_From_UTF8 (File_Path)))));
      --  Return the registry entry to use as the base of the location of
      --  the provided file path.

      function Make_Artifact_Location
        (File_Path : String; Relative_To_Base_Dir : Boolean := False)
         return ST.artifactLocation;
      --  Create an artifact location SARIF object from the provided file
      --  path. If ``Relative_To_Base_Dir`` is True, the returned artifact
      --  location is expressed relatively to the base directory
      --  registered for the file's filesystem root.

      function Make_Artifact_Location
        (File_Path : String; Relative_To_Base_Dir : Boolean := False)
         return ST.artifactLocation is
      begin
         if Relative_To_Base_Dir then
            declare
               Base : constant Base_Dir_Value := Get_Base_Dir (File_Path);
            begin
               return
                 (uri       =>
                    To_Virtual_String
                      (String
                         (Unix_Style_Full_Name
                            (Create
                               (Relative_Path
                                  (Create_From_UTF8 (File_Path),
                                   Base.Base_Dir))))),
                  uriBaseId => To_Virtual_String (To_String (Base.Id)),
                  others    => <>);
            end;
         else
            return
              (uri => To_Virtual_String (To_Uri (File_Path)), others => <>);
         end if;
      end Make_Artifact_Location;

      function Make_Location
        (File_Path : String; Line : Natural; Column : Natural)
         return ST.location;
      --  Build a SARIF location from a file path, a line and a column number.

      function Make_Location
        (File_Path : String; Line : Natural; Column : Natural)
         return ST.location
      is
         Loc  : ST.location;
         Phys : ST.physicalLocation;
         Reg  : ST.region;
      begin
         --  We start by describing the concerned file by its URI
         Phys.artifactLocation :=
           (Is_Set => True,
            Value  =>
              Make_Artifact_Location
                (File_Path, Relative_To_Base_Dir => True));

         --  Then we create a region from provided line and column
         Reg.startLine := (Is_Set => True, Value => Line);
         Reg.startColumn := (Is_Set => True, Value => Column);
         Phys.region := (Is_Set => True, Value => Reg);

         --  Finally, we construct the result object and we return it
         Loc.physicalLocation := (Is_Set => True, Value => Phys);
         return Loc;
      end Make_Location;

      function Make_Config
        (R_Id : Rule_Id; Instance : Rule_Instance_Access)
         return ST.reportingConfiguration;
      --  Build a SARIF rule configuration object from the provided rule and
      --  an instance of it. If the provided instance is null, the default one
      --  is used

      function Make_Config
        (R_Id : Rule_Id; Instance : Rule_Instance_Access)
         return ST.reportingConfiguration
      is
         I      : Rule_Instance_Access;
         Args   : Rule_Commands.Rule_Argument_Vectors.Vector;
         Params : ST.propertyBag;
         Res    : ST.reportingConfiguration;
      begin
         --  Set the rule as enabled
         Res.enabled := True;

         --  If no instance has been provided, create the default one.
         --  Compiler-based rules have no `Rule_Info` in `All_Rules` and no
         --  generic default instance, so just report them as enabled.
         if Instance = null then
            if Is_Compiler_Rule (R_Id) then
               return Res;
            end if;

            I := All_Rules (R_Id).Create_Instance (False);
            I.Source_Mode := General;
            I.Rule := R_Id;
         else
            I := Instance;
         end if;

         --  Fill the configuration SARIF object
         I.Map_Parameters (Args);
         for Arg of Args loop
            Params.Additional_Properties.Append
              ((Kind => Key_Name, Key_Name => To_Virtual_String (Arg.Name)));
            Params.Additional_Properties.Append
              ((Kind         => String_Value,
                String_Value => To_Virtual_String (Arg.Value)));
         end loop;
         Res.parameters := (Is_Set => True, Value => Params);

         --  Free the default instance if one has been created
         if Instance = null then
            Free (I);
         end if;

         return Res;
      end Make_Config;

      function Make_Fix (Original_Fix : ST.fix) return ST.fix;
      --  Create a SARIF fix object from an original one by relativizing all
      --  URIs in it.

      function Make_Fix (Original_Fix : ST.fix) return ST.fix is
         Res : ST.fix;
      begin
         --  Forward unchanged values to the result
         Res.description := Original_Fix.description;
         Res.properties := Original_Fix.properties;

         --  Now relativize all artifact changes
         if not Original_Fix.artifactChanges.Is_Null then
            for I in 1 .. Original_Fix.artifactChanges.Length loop
               declare
                  Original_Change : ST.artifactChange renames
                    Original_Fix.artifactChanges (I);
                  Change          : ST.artifactChange;
               begin
                  --  Forward replacements to the final change object
                  Change.replacements := Original_Change.replacements;

                  --  Now relativize the artifact location
                  Change.artifactLocation :=
                    Make_Artifact_Location
                      (URI_To_Path
                         (To_UTF_8_String
                            (Original_Change.artifactLocation.uri)),
                       Relative_To_Base_Dir => True);

                  Res.artifactChanges.Append (Change);
               end;
            end loop;
         end if;

         --  Finally, return the result
         return Res;
      end Make_Fix;

      Env_Var_White_List : constant Case_Insensitive_String_Sets.Set :=
        ["PATH",
         "LD_LIBRARY_PATH",
         "GNATCHECK_WORKER",
         "GPR_PROJECT_PATH",
         "GPR_TOOL",
         "TERM",
         "LKQL_PATH"];
      --  Set of environment variables to include in the SARIF report. If you
      --  change this list, please keep it synced with the one with the same
      --  name in "testsuite/drivers/gnatcheck_driver.py".

      procedure Add_Env_Var (Name, Value : String);
      --  Add an environment variable to the SARIF invocation object.

      procedure Add_Env_Var (Name, Value : String) is
      begin
         if Env_Var_White_List.Contains (Name) then
            Invocation.environmentVariables.Append
              ((Kind => Key_Name, Key_Name => To_Virtual_String (Name)));
            Invocation.environmentVariables.Append
              ((Kind         => String_Value,
                String_Value => To_Virtual_String (Value)));
         end if;
      end Add_Env_Var;

      function Compute_Sha256 (File_Path : String) return String;
      --  Compute the SHA-256 digest of the file designated by ``File_Path``,
      --  as a lower-case hexadecimal string. Returns an empty string if the
      --  file cannot be read.

      function Compute_Sha256 (File_Path : String) return String is
         Content : GNAT.OS_Lib.String_Access :=
           Read_File (Create_From_UTF8 (File_Path));
      begin
         if Content = null then
            return "";
         end if;

         return Res : constant String := GNAT.SHA256.Digest (Content.all) do
            Free (Content);
         end return;
      end Compute_Sha256;

      function Make_Artifact (SF : SF_Id) return ST.artifact;
      --  Build a SARIF artifact object describing the source file SF,
      --  including its location and SHA-256 hash.

      function Make_Artifact (SF : SF_Id) return ST.artifact is
         File_Path : constant String := Source_Name (SF);
         Hash      : constant String := Compute_Sha256 (File_Path);
         Res       : ST.artifact;
      begin
         Res.location :=
           (Is_Set => True,
            Value  =>
              Make_Artifact_Location
                (File_Path, Relative_To_Base_Dir => True));
         Res.sourceLanguage := To_Virtual_String ("ada");
         if Hash /= "" then
            Res.hashes.Append ((Kind => Start_Object));
            Res.hashes.Append
              ((Kind => Key_Name, Key_Name => To_Virtual_String ("sha-256")));
            Res.hashes.Append
              ((Kind         => String_Value,
                String_Value => To_Virtual_String (Hash)));
            Res.hashes.Append ((Kind => End_Object));
         end if;
         return Res;
      end Make_Artifact;
   begin
      --  Group every analyzed file that will appear in the report by
      --  its filesystem root
      for Diag of Collector.All_Error_Messages loop
         Add_File_To_Root_Groups (Source_Name (Diag.SF));

         --  Also add files referenced in the diagnostics auto-fix if there
         --  is one.
         if Diag.Auto_Fix.Is_Set then
            for I in 1 .. Diag.Auto_Fix.Value.artifactChanges.Length loop
               declare
                  Change : ST.artifactChange renames
                    Diag.Auto_Fix.Value.artifactChanges (I);
               begin
                  Add_File_To_Root_Groups
                    (URI_To_Path
                       (To_UTF_8_String (Change.artifactLocation.uri)));
               end;
            end loop;
         end if;
      end loop;

      --  Build the registry of URI bases: one entry for the project
      --  directory (or the working directory), and one additional entry
      --  per other filesystem root actually referenced by the analyzed
      --  sources (e.g. another drive on Windows), using the greatest
      --  common path of the sources found on that root as base
      --  directory. This must be done before any location is built, as
      --  the greatest common path of a root is only known once every
      --  source on that root has been seen.
      Base_Dir_Registry.Insert
        (Get_Root (Uri_Base_Dir),
         (Base_Dir => Uri_Base_Dir,
          Id       => To_Unbounded_String (Uri_Base_Dir_Id)));

      --  For each root not already covered by the primary base
      --  directory, register a new one using the greatest common path
      --  of its files
      for C in Root_Groups.Iterate loop
         declare
            Root        : constant Virtual_File := Root_Groups_Maps.Key (C);
            Group_Files : constant File_Sets.Set :=
              Root_Groups_Maps.Element (C);
            Files       :
              constant GNATCOLL.VFS.File_Array
                         (1 .. Natural (Group_Files.Length)) :=
                [for F of Group_Files => F];
            Base_Dir    : constant Virtual_File :=
              (if Files'Length = 1
               then Get_Parent (Files (1))
               else Greatest_Common_Path (Files));
         begin
            Base_Dir.Ensure_Directory;
            if not Base_Dir_Registry.Contains (Root) then
               Base_Dir_Registry.Insert
                 (Root,
                  (Base_Dir => Base_Dir,
                   Id       => To_Unbounded_String (Make_Base_Dir_Id (Root))));
            end if;
         end;
      end loop;

      --  Set driver "constant" values
      Driver.name := To_Virtual_String (Lkql_Checker_Mode_Image);
      Driver.organization := To_Virtual_String ("AdaCore");
      Driver.informationUri :=
        To_Virtual_String
          ("https://docs.adacore.com/live/wave/lkql/html/gnatcheck_rm/"
           & "gnatcheck_rm.html");
      Driver.version := To_Virtual_String (Lkql_Checker_Version);

      --  Build the active rules list and collect additional instances
      for Cursor in All_Rules.Iterate loop
         declare
            R_Id             : constant Rule_Id := Rule_Map.Key (Cursor);
            Rule             : constant Rule_Info := Rule_Map.Element (Cursor);
            Default_Instance : Rule_Instance_Access := null;
            Descriptor       : ST.reportingDescriptor;
         begin
            if Is_Enabled (Rule) then
               for Instance of Rule.Instances loop
                  if Instance.Is_Alias then
                     Additional_Instances.Append (Instance);
                  else
                     Default_Instance := Instance;
                  end if;
               end loop;

               Descriptor.id := To_Virtual_String (Lower_Name (Rule));
               Descriptor.name := To_Virtual_String (Rule.Name);
               if Rule.Message /= Null_Unbounded_String
                 and then Rule.Message /= Rule.Name
               then
                  declare
                     Short_Desc : ST.multiformatMessageString;
                  begin
                     Short_Desc.text := To_Virtual_String (Rule.Message);
                     Descriptor.shortDescription :=
                       (Is_Set => True, Value => Short_Desc);
                  end;
               end if;
               if Rule.Help_Info /= Null_Unbounded_String
                 and then Rule.Help_Info /= Rule.Message
               then
                  declare
                     Help : ST.multiformatMessageString;
                  begin
                     Help.text := To_Virtual_String (Rule.Help_Info);
                     Descriptor.help := (Is_Set => True, Value => Help);
                  end;
               end if;
               Descriptor.defaultConfiguration :=
                 (Is_Set => True,
                  Value  => Make_Config (R_Id, Default_Instance));
               Driver.rules.Append (Descriptor);
            end if;
         end;
      end loop;

      --  Now add rule instances
      for Instance of Additional_Instances loop
         declare
            R_Id       : constant Rule_Id := Instance.Rule;
            Descriptor : ST.reportingDescriptor;
            Relation   : ST.reportingDescriptorRelationship;
         begin
            --  Relate the instance to its rule
            Relation.target :=
              (id => To_Virtual_String (Get_Id_Text (R_Id)), others => <>);

            --  Then add the instance as an active rule
            Descriptor.id :=
              To_Virtual_String (To_Lower (Instance.Instance_Name));
            Descriptor.name := To_Virtual_String (Instance.Instance_Name);
            Descriptor.relationships.Append (Relation);
            Descriptor.defaultConfiguration :=
              (Is_Set => True, Value => Make_Config (R_Id, Instance));
            Driver.rules.Append (Descriptor);
         end;
      end loop;

      --  Compiler-based rules (warnings, style checks and restrictions)
      --  have no `Rule_Info` in `All_Rules`, so they are not covered by the
      --  loops above: add their descriptors here, together with those of
      --  their instances/aliases.
      for R_Id of Compiler_Rule_Ids loop
         if Is_Enabled (R_Id) then
            declare
               Instance        : aliased Compiler_Instance :=
                 (Is_Alias    => False,
                  Rule        => R_Id,
                  Source_Mode => General,
                  others      => <>);
               Instance_Access : constant Rule_Instance_Access :=
                 Instance'Unchecked_Access;
               Descriptor      : ST.reportingDescriptor;
            begin
               for I of All_Rule_Instances loop
                  if I.Rule = R_Id then
                     Instance.Arguments.Append_Vector
                       (Compiler_Instance (I.all).Arguments);
                  end if;
               end loop;

               Descriptor.id := To_Virtual_String (Rule_Name (R_Id));
               Descriptor.name := To_Virtual_String (Rule_Name (R_Id));
               Descriptor.defaultConfiguration :=
                 (Is_Set => True,
                  Value  => Make_Config (R_Id, Instance_Access));
               Driver.rules.Append (Descriptor);
            end;
         end if;
      end loop;

      --  Place the driver in the SARIF run object
      Run.tool := (driver => Driver, others => <>);

      --  Set the base URI(s) of the run
      Run.originalUriBaseIds.Append ((Kind => Start_Object));
      for E of Base_Dir_Registry loop
         Run.originalUriBaseIds.Append
           ((Kind     => Key_Name,
             Key_Name => To_Virtual_String (To_String (E.Id))));
         Run.originalUriBaseIds.Append ((Kind => Start_Object));
         Run.originalUriBaseIds.Append
           ((Kind => Key_Name, Key_Name => To_Virtual_String ("uri")));
         Run.originalUriBaseIds.Append
           ((Kind         => String_Value,
             String_Value =>
               To_Virtual_String
                 (To_Uri (E.Base_Dir.Display_Full_Name (Normalize => True)))));
         Run.originalUriBaseIds.Append
           ((Kind => Key_Name, Key_Name => To_Virtual_String ("description")));
         Run.originalUriBaseIds.Append ((Kind => Start_Object));
         Run.originalUriBaseIds.Append
           ((Kind => Key_Name, Key_Name => To_Virtual_String ("text")));
         Run.originalUriBaseIds.Append
           ((Kind         => String_Value,
             String_Value =>
               To_Virtual_String
                 (if To_String (E.Id) = Uri_Base_Dir_Id
                  then
                    "Project directory if one has been used, working"
                    & " directory otherwise"
                  else
                    "Root directory of analyzed source files sharing a"
                    & " filesystem root distinct from "
                    & Uri_Base_Dir_Id)));
         Run.originalUriBaseIds.Append ((Kind => End_Object));
         Run.originalUriBaseIds.Append ((Kind => End_Object));
      end loop;
      Run.originalUriBaseIds.Append ((Kind => End_Object));

      --  Iterate over all diagnostics and build SARIF results
      for Diag of Collector.All_Error_Messages loop
         case Diag.Kind is
            when Rule_Violation =>
               --  When the result is a rule violation, create a result object
               declare
                  Res : ST.result;
                  Loc : constant ST.location :=
                    Make_Location
                      (Source_Name (Diag.SF),
                       Natural (Diag.Sloc.Line),
                       Natural (Diag.Sloc.Column));
               begin
                  Res.ruleId :=
                    To_Virtual_String
                      (To_Lower
                         (if Diag.Instance /= null
                          then Instance_Name (Diag.Instance.all)
                          else Rule_Name (Diag.Rule)));
                  Res.level := (Is_Set => True, Value => SE.warning);
                  Res.message.text := To_Virtual_String (Diag.Message);
                  Res.locations.Append (Loc);
                  if Diag.Justification /= Null_Unbounded_String then
                     declare
                        Supp : ST.suppression;
                     begin
                        Supp.kind := SE.inSource;
                        Supp.location := (Is_Set => True, Value => Loc);
                        Supp.justification :=
                          To_Virtual_String (Diag.Justification);
                        Res.suppressions.Append (Supp);
                     end;
                  end if;

                  --  If the diagnostics has an auto-fix object, refine it to
                  --  relativize its URIs and add it to the result.
                  if Diag.Auto_Fix.Is_Set then
                     Res.fixes.Append (Make_Fix (Diag.Auto_Fix.Value));
                  end if;

                  Run.results.Append (Res);
               end;

            when others         =>
               declare
                  Notif : ST.notification;
                  Loc   : constant ST.location :=
                    Make_Location
                      (Source_Name (Diag.SF),
                       Natural (Diag.Sloc.Line),
                       Natural (Diag.Sloc.Column));
                  Level : constant SE.notification_level :=
                    (if Diag.Kind = Exemption_Warning
                     then SE.warning
                     else SE.error);
               begin
                  Notif.message.text :=
                    To_Virtual_String (Diag.Annotated_Message);
                  Notif.level := (Is_Set => True, Value => Level);
                  Notif.locations.Append (Loc);
                  Invocation.toolExecutionNotifications.Append (Notif);
               end;
         end case;
      end loop;

      --  Set useful information about the invocation
      Invocation.workingDirectory :=
        (Is_Set => True,
         Value  => Make_Artifact_Location (Normalize_Pathname ("./")));
      Invocation.commandLine := To_Virtual_String (Get_Command_Line);
      for Arg in 1 .. Ada.Command_Line.Argument_Count loop
         Invocation.arguments.Append
           (To_Virtual_String (Ada.Command_Line.Argument (Arg)));
      end loop;
      Invocation.environmentVariables.Append
        ((Kind => VSS.JSON.Streams.Start_Object));
      Iterate (Add_Env_Var'Access);
      Invocation.environmentVariables.Append
        ((Kind => VSS.JSON.Streams.End_Object));
      Invocation.startTimeUtc :=
        To_Virtual_String (Image (Start_Time, ISO_Time));
      Invocation.endTimeUtc := To_Virtual_String (Image (End_Time, ISO_Time));
      if Early_Args.Log_Enabled then
         Invocation.stderr :=
           (Is_Set => True,
            Value  => Make_Artifact_Location (Get_Log_File_Path));
      end if;
      Invocation.exitCode := (Is_Set => True, Value => Exit_Code);
      Invocation.executionSuccessful :=
        Exit_Code = E_Success or else Exit_Code = E_Violation;
      Run.invocations.Append (Invocation);

      --  List all scanned sources as SARIF artifacts, together with their
      --  SHA-256 hash.
      for SF in First_SF_Id .. Last_Argument_Source loop
         if Source_Info (SF) /= Ignore_Unit then
            Run.artifacts.Append (Make_Artifact (SF));
         end if;
      end loop;

      --  Assemble results in the SARIF root and write the final report
      Root.runs.Append (Run);
      Write_SARIF_Root (Root, Output_File);
   end Generate_SARIF_Report;

   ----------------------
   -- Write_SARIF_Root --
   ----------------------

   procedure Write_SARIF_Root (Root : SARIF.Types.Root; Output_File : String)
   is
      Writer : VSS.JSON.Push_Writers.JSON_Simple_Push_Writer;
      Mem    :
        aliased VSS.Text_Streams.Memory_UTF8_Output.Memory_UTF8_Output_Stream;
      File   : File_Type;
   begin
      Writer.Set_Stream (Mem'Unchecked_Access);
      Writer.Start_Document;
      SARIF.Types.Outputs.Output_Root (Writer, Root);
      Writer.End_Document;
      Open_Or_Create (Output_File, Out_File, File);
      Put_Line
        (File,
         VSS.Stream_Element_Vectors.Conversions.Unchecked_To_String
           (Mem.Buffer));
      Close (File);
   end Write_SARIF_Root;

end Lkql_Checker.Diagnostics.Report;
