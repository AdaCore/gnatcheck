--
--  Copyright (C) 2005-2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

with Ada.Characters.Handling; use Ada.Characters.Handling;
with Ada.Containers;
with Ada.Directories;         use Ada.Directories;
with Ada.Strings;             use Ada.Strings;
with Ada.Strings.Fixed;       use Ada.Strings.Fixed;
with Ada.Strings.Unbounded;

with DOM.Core.Elements; use DOM.Core.Elements;

with GNAT.Case_Util;
with GNAT.Regpat; use GNAT.Regpat;

with Lkql_Checker.File_Utilities;   use Lkql_Checker.File_Utilities;
with Lkql_Checker.Ids;              use Lkql_Checker.Ids;
with Lkql_Checker.Options;          use Lkql_Checker.Options;
with Lkql_Checker.Output;           use Lkql_Checker.Output;
with Lkql_Checker.Projects;         use Lkql_Checker.Projects;
with Lkql_Checker.Rules.Rule_Table; use Lkql_Checker.Rules.Rule_Table;
with Lkql_Checker.Source_Table;     use Lkql_Checker.Source_Table;
with Lkql_Checker.String_Utilities; use Lkql_Checker.String_Utilities;
with Lkql_Checker.XML;              use Lkql_Checker.XML;

with GNATCOLL.JSON; use GNATCOLL.JSON;
with GNATCOLL.OS.FS;
with GNATCOLL.VFS;  use GNATCOLL.VFS;

with Langkit_Support.Slocs; use Langkit_Support.Slocs;

with SARIF.Types.Inputs;

with VSS.JSON.Pull_Readers.Simple;
with VSS.Stream_Element_Vectors.Conversions;
with VSS.Strings;
with VSS.Strings.Conversions;
with VSS.Text_Streams.Memory_UTF8_Input;

package body Lkql_Checker.Compiler is

   use Rident;

   Style_Options_String : String_Access := new String'("-gnaty");
   --  Stores parameters of the Style_Checks

   Warning_Options_String : String_Access := new String'("-gnatw");
   --  Stores parameters of the Warnings rule

   type Message_Kinds is (Not_A_Message, Warning, Style, Restriction, Error);

   function To_Mixed (A : String) return String
   renames GNAT.Case_Util.To_Mixed;

   function Spawn_Process
     (Executable_Name : String;
      Args            : String_Vector;
      Stdout_File     : String;
      Stderr_File     : String := "") return Process_Handle;
   --  Spawn a non blocking process from an executable name and an argument
   --  vector.
   --  You can specify output files for the process' stdout and stderr. If
   --  ``Stderr_File`` is an empty string, then stderr is redirected to stdout
   --  and captured in ``Stdout_File``.

   function Spawn_LKQL
     (Rule_File, Source_File, Output_File : String; Parse_Rule_File : Boolean)
      return Process_Handle;
   --  Spawn a non blocking LKQL process with the provided ``Rule_File`` and
   --  ``Source_File``. Place all output of LKQL in the ``Output_File``.
   --
   --  If ``Parse_Rule_File`` is true, only process the provided rule file to
   --  extract the config from it without running the checking process.

   procedure Process_Style_Options (Param : String);
   --  Stores Param as parameter of the compiler -gnaty... option as is,
   --  (if some -gnaty... parameter has already been stored, appends Param to
   --  it.)

   function Adjust_Message
     (Diag : String; Message_Kind : Message_Kinds) return String;
   --  Does the following adjustments:
   --
   --  * Remove from the diagnostic message the reference to the configuration
   --    file with restriction pragmas that is created by the driver.
   --
   --  * Remove warning and style markers for Warning, Style, Restriction
   --    messages.
   --
   --  * If Lkql_Checker.Options.Mapping_Mode is ON, annotates the message by
   --    adding the compiler check (if for a warning message '.d' is specified,
   --    the trailing part that indicates the warning message that causes this
   --    warning is removed from the diagnostic, and the corresponding warning
   --    parameter is added to the annotation, as well as the user synonym, if
   --    any.

   function Annotation
     (Message_Kind : Message_Kinds; Parameter : String) return String;
   --  Returns annotation to be added to the compiler diagnostic message if
   --  Lkql_Checker.Options.Mapping_Mode is ON. Parameter, if non-empty, is the
   --  parameter of '-gnatw/y' option that causes the diagnostic

   function Get_Rule_Id (Check : Message_Kinds) return Rule_Id;
   --  Returns the Id corresponding to the given compiler check

   function Path_Index (Source, Pattern : String) return Integer;
   --  Returns the index of the first occurrence of the path represented by
   --  ``Pattern`` inside the ``Source`` string.
   --  This function treats the provided path as case-insensitive on Windows
   --  systems.

   ---------------------------------
   -- Target information fetching --
   ---------------------------------

   function Get_Available_Targets return String_Sets.Set;
   --  Call the ``gprconfig`` tool to list all currently available targets. If
   --  you want the list of available targets when the driver has been
   --  started, use the ``Available_Targets`` global to avoid useless calls.

   function Get_Available_Targets return String_Sets.Set is
      Res                    : String_Sets.Set;
      GPRConfig_Exec         : String_Access :=
        Locate_Exec_On_Path ("gprconfig");
      Args                   : GNAT.OS_Lib.Argument_List (1 .. 2);
      Return_Code            : Integer := -1;
      Output_File_Descriptor : File_Descriptor;
      Output_File_Name       : String_Access;
      Output_File            : File_Type;
   begin
      --  If no regular "gprconfig" has been found, look for the gnatsas one
      if GPRConfig_Exec = null then
         GPRConfig_Exec := Locate_Exec_On_Path ("gnatsas-gprconfig");

         --  If the gnatsas "gprconfig" is not available, look for the codepeer
         --  one (for retro-compatibility purposes).
         if GPRConfig_Exec = null then
            GPRConfig_Exec := Locate_Exec_On_Path ("codepeer-gprconfig");

            --  If the result is still null, return the empty list, meaning
            --  that no target is available.
            if GPRConfig_Exec = null then
               return Res;
            end if;
         end if;
      end if;

      --  Create the temporary file to get the "gprbuild" output
      Create_Temp_Output_File (Output_File_Descriptor, Output_File_Name);

      --  Prepare the argument list
      Args (1) := new String'("--show-targets");
      Args (2) := new String'("--config=Ada");

      --  Spawn "gprconfig" to fetch the list of available targets
      Spawn
        (Program_Name           => GPRConfig_Exec.all,
         Args                   => Args,
         Output_File_Descriptor => Output_File_Descriptor,
         Return_Code            => Return_Code,
         Err_To_Out             => False);

      --  Parse the output to fill the result if the return code is successful
      if Return_Code = 0 then
         Open (Output_File, In_File, Output_File_Name.all);

         --  Skip the first header line of the result since it doesn't contain
         --  relevant information.
         Skip_Line (Output_File);

         while not End_Of_File (Output_File) loop
            Res.Include (Get_Line (Output_File));
         end loop;
         Close (Output_File);
      end if;

      --  Release allocated resources and delete the temporary file
      Close (Output_File_Descriptor);
      Delete_File (Output_File_Name.all);
      Free (GPRConfig_Exec);
      Free (Output_File_Name);
      for I in Args'Range loop
         Free (Args (I));
      end loop;

      --  Finally return the set of available targets
      return Res;
   end Get_Available_Targets;

   Available_Targets : constant String_Sets.Set := Get_Available_Targets;
   --  Cache containing all available targets when the driver has been
   --  started.

   ---------------------------------------------------------
   -- Data structures and routines for restriction checks --
   ---------------------------------------------------------

   subtype Option_Parameter is Natural;

   type Restriction_State is record
      Active : Boolean;
      Param  : String_Vector;
   end record;
   --  We can not use Option_Parameter here, because some restrictions (e.g.
   --  Max_Task_Entries) may be active and may have zero parameter

   Restriction_Setting : array (All_Restrictions) of Restriction_State :=
     [others => (False, String_Vectors.Empty_Vector)];
   --  This array represents only restrictions that are values of
   --  System.Rident.Restriction_Id. But we need to process restrictions that
   --  are not included in values of this type.

   type Special_Restriction_Id is
     (Not_A_Special_Restriction_Id,
      No_Dependence,
      No_Specification_Of_Aspect,
      No_Use_Of_Entity);

   subtype All_Special_Restrictions is
     Special_Restriction_Id range No_Dependence .. No_Use_Of_Entity;
   --  All special restrictions, excluding Not_A_Special_Restriction_Id.

   subtype All_Special_Parameter_Restrictions is
     Special_Restriction_Id range No_Dependence .. No_Use_Of_Entity;
   --  All special restrictions that have a parameter

   procedure Get_Restriction_Id
     (Restriction_Name : String;
      R_Id             : in out Restriction_Id;
      Special_R_Id     : in out Special_Restriction_Id);
   --  Get the identifier of the restriction correspinding to the given
   --  ``Restriction_Name``. This restriction may be a "special" restriction.

   function Needs_Parameter_In_Exemption
     (R : Restriction_Id; SR : Special_Restriction_Id) return Boolean;
   --  Checks if R or SR denotes a restriction that needs a restriction
   --  parameter if used in parametric rule exemption (such as
   --  'No_Dependence => Foo).

   Special_Restriction_Setting : array (All_Special_Restrictions) of Boolean :=
     [others => False];
   --  This array only indicates if a given special restriction is ON or OFF,
   --  we cannot store any restriction parameter information, because
   --  parameter format is restriction-specific

   package Forbidden_Units_Dictionary is new
     Simple_String_Dictionary
       (Dictionary_Name => "Forbidden units dictionary");

   package Forbidden_Entities_Dictionary is new
     Simple_String_Dictionary
       (Dictionary_Name => "Forbidden entities dictionary");

   package Forbidden_Aspects_Dictionary is new
     Simple_String_Dictionary
       (Dictionary_Name => "Forbidden aspects dictionary");

   --------------------
   -- Adjust_Message --
   --------------------

   function Adjust_Message
     (Diag : String; Message_Kind : Message_Kinds) return String
   is
      Result : constant String :=
        (case Message_Kind is
           when Warning | Restriction =>
             (declare
                Idx : constant Natural := Index (Diag, "warning: ");
              begin
                (if Idx = 0
                 then Diag
                 else
                   Diag (Diag'First .. Idx - 1)
                   & Diag (Idx + 9 .. Diag'Last))),
           when Style                 =>
             (declare
                Idx : constant Natural := Index (Diag, "(style) ");
              begin
                (if Idx = 0
                 then Diag
                 else
                   Diag (Diag'First .. Idx - 1)
                   & Diag (Idx + 8 .. Diag'Last))),
           when others                => Diag);

      Last_Idx  : Natural;
      Diag_End  : Natural;
      Par_Start : Natural := Result'First;
      Par_End   : Natural := 0;
      Sep_Idx   : Natural := 0;

   begin
      Last_Idx := Path_Index (Result, Checker_Config_File.all);

      if Last_Idx = 0 then
         Last_Idx := Result'Last;
      else
         Last_Idx := Last_Idx - 5;
      end if;

      if Tool_Args.Show_Rule.Get then
         if Message_Kind in Warning | Style then
            Diag_End :=
              Index
                (Source  => Result (Result'First .. Last_Idx),
                 Pattern =>
                   (if Message_Kind = Warning then "[-gnatw" else "[-gnaty"),
                 Going   => Backward);

            if Diag_End = 0 then
               Diag_End := Last_Idx;
            else
               Par_Start := Diag_End + 7;
               Par_End := Par_Start;

               if Result (Par_End) in '.' | '_' then
                  Par_End := Par_End + 1;
               end if;

               Diag_End := Diag_End - 2;
            end if;

            return
              Result (Result'First .. Diag_End)
              & Annotation (Message_Kind, Result (Par_Start .. Par_End));
         else
            Diag_End := Last_Idx;
            if Index (Result, "of restriction ") /= 0 then
               Par_Start := Index (Result, "of restriction ") + 16;
               Par_End := Index (Result (Par_Start .. Diag_End), """") - 1;
               Sep_Idx := Index (Result (Par_Start .. Diag_End), "=");

               if Sep_Idx /= 0 then
                  Par_End := Sep_Idx - 1;
                  while Par_End > Par_Start and then Result (Par_End) = ' '
                  loop
                     Par_End := @ - 1;
                  end loop;
               end if;

            elsif Index (Result, "violates restriction ") /= 0 then
               Par_Start := Index (Result, "violates restriction ") + 21;
               Par_End := Index (Result (Par_Start .. Result'Last), " at") - 1;
            end if;

            return
              Result (Result'First .. Diag_End)
              & Annotation
                  (Message_Kind, To_Lower (Result (Par_Start .. Par_End)));
         end if;
      else
         return Result (Result'First .. Last_Idx);
      end if;
   end Adjust_Message;

   ---------------------
   -- Load_SARIF_Root --
   ---------------------

   function Load_SARIF_Root
     (File_Name : String; Root : out SARIF.Types.Root) return Boolean
   is
      File   : constant Virtual_File := Create (+File_Name);
      Input  :
        aliased VSS.Text_Streams.Memory_UTF8_Input.Memory_UTF8_Input_Stream;
      Reader : VSS.JSON.Pull_Readers.Simple.JSON_Simple_Pull_Reader;
      Ok     : Boolean := True;
   begin
      --  Check that the provided file path is a regular file
      if not Is_Regular_File (File) then
         Error ('"' & File_Name & """ is not a file");
         Detected_Internal_Error := @ + 1;
         return False;
      end if;

      --  Now load the file content in the JSON reader
      Input.Set_Data
        (VSS.Stream_Element_Vectors.Conversions.Unchecked_From_Unbounded_String
           (Ada.Strings.Unbounded.To_Unbounded_String
              (Read_File (File).To_String)));
      Reader.Set_Stream (Input'Unchecked_Access);
      Reader.Read_Next;

      --  Check that the file content is a valid JSON document
      if not Reader.Is_Start_Document then
         Error ("invalid SARIF output from worker: " & File_Name);
         Detected_Internal_Error := @ + 1;
         return False;
      end if;

      --  Then load the file as a SARIF report
      Reader.Read_Next;
      SARIF.Types.Inputs.Input_Root (Reader, Root, Ok);

      --  If there was an error during the loading, report it
      if not Ok then
         Error
           ("invalid or empty SARIF output from worker, see "
            & File_Name
            & " for raw output");
         Detected_Internal_Error := @ + 1;
         return False;
      end if;

      --  Return the success
      return True;
   end Load_SARIF_Root;

   ---------------------------------
   -- Process_SARIF_Notifications --
   ---------------------------------

   procedure Process_SARIF_Notifications
     (Collector     : in out Diagnostic_Collector;
      Notifs        : SARIF.Types.notification_Vector;
      Error_Counter : in out Integer)
   is
      use SARIF.Types;
      use SARIF.Types.Enum;
      use VSS.Strings.Conversions;

      function Lower_First_Char (Source : String) return String
      is (To_Lower (Source (Source'First))
          & Source (Source'First + 1 .. Source'Last));
      --  Get the ``Source`` string with the first character lowered.

      function Filter_Hints
        (Source : location_Vector; Opt_Out : Boolean) return location_Vector;
      --  Return a new locations vector with all elements in ``Source`` that
      --  are / aren't hints location, following ``Opt_Out``.

      function Filter_Hints
        (Source : location_Vector; Opt_Out : Boolean) return location_Vector
      is
         Res : location_Vector;
      begin
         if not Source.Is_Null then
            for I in 1 .. Source.Length loop
               if Opt_Out xor Source (I).message.Is_Set then
                  Res.Append (Source (I));
               end if;
            end loop;
         end if;
         return Res;
      end Filter_Hints;
   begin
      for I in 1 .. Notifs.Length loop
         declare
            Notif : notification renames Notifs (I);

            --  Get the message of the notification. Lower the first character
            --  because LKQL messages start with an upper-case character while
            --  GNATcheck ones don't.
            Msg : constant String :=
              Lower_First_Char (To_UTF_8_String (Notif.message.text));

            --  From all notification locations discriminate those with a
            --  message (hints) from those without (main location).
            Locations      : constant location_Vector :=
              Filter_Hints (Notif.locations, Opt_Out => True);
            Hint_Locations : constant location_Vector :=
              Filter_Hints (Notif.locations, Opt_Out => False);

            --  Get the SARIF source location of the notification
            Sarif_Physical_Location : constant Optional_physicalLocation :=
              (if Locations.Length >= 1
               then Locations (1).physicalLocation
               else (Is_Set => False));

            --  Get the full path of the file this notification is about
            Path : constant String :=
              (if Sarif_Physical_Location.Is_Set
               then
                 URI_To_Path
                   (To_UTF_8_String
                      (Sarif_Physical_Location
                         .Value
                         .artifactLocation
                         .Value
                         .uri))
               else "");

            --  Try to get the Ada source file this notification is about
            Ada_Source_Id : constant SF_Id :=
              (if Path /= "" then File_Find (Path) else No_SF_Id);

            --  Extract the source location from the SARIF physical location
            Sloc : constant Source_Location :=
              (if Sarif_Physical_Location.Is_Set
               then
                 (declare
                    Region : SARIF.Types.region renames
                      Sarif_Physical_Location.Value.region.Value;
                  begin
                    (Line_Number (Region.startLine.Value),
                     Column_Number (Region.startColumn.Value)))
               else (1, 2));

            --  Create the location string of the main diagnostic to report
            Location_String : constant String :=
              (if Path /= ""
               then
                 (if Tool_Args.Full_Source_Locations.Get
                  then Path
                  else Simple_Name (Path))
                 & ":"
                 & Image (Sloc)
               else "");

            --  Flag to prevent useless hint processing when the notification
            --  is recorded as a diagnostic.
         begin
            --  Report the main notification to the user
            if Notif.level.Is_Set and then Notif.level.Value = error then
               --  If the notification is about an Ada source file, record a
               --  diagnostic for it.
               if Present (Ada_Source_Id) then
                  Store_Diagnostic
                    (Collector,
                     Full_File_Name => Path,
                     Message        => "error: " & Msg,
                     Sloc           => Sloc,
                     Kind           => Compiler_Error,
                     SF             => Ada_Source_Id);

                  --  Do not process hints for such notifications
                  goto Next;
               else
                  Error_Counter := @ + 1;
                  Error (Msg, Location_String);
               end if;
            elsif Notif.level.Is_Set and then Notif.level.Value /= warning then
               Info (Msg, Location_String);
            else
               --  Covers level=warning and absent level (SARIF default).

               --  If the message is about a missing file, handle is specially
               if Match (Match_Missing_File, Msg) then
                  --  If the warning is about a missing file but the request
                  --  origin is not a file that GNATcheck analyzed, skip this
                  --  notification.
                  if not Present (Ada_Source_Id) then
                     goto Next;
                  end if;

                  --  Otherwise set the corresponding flag to true
                  Missing_File_Detected := True;
               end if;

               --  Finally, emit the warning message
               Warning (Msg, Location_String);
            end if;

            --  Now handle hints related to this notification
            for J in 1 .. Hint_Locations.Length loop
               declare
                  H : location renames Hint_Locations (J);

                  --  Get the hint message
                  Hint_Msg : constant String :=
                    Lower_First_Char (To_UTF_8_String (H.message.Value.text));

                  --  Since a hint always has a location in SARIF reports
                  --  generated by LKQL workers, get the path
                  --  unconditionally.
                  Hint_Path : constant String :=
                    URI_To_Path
                      (To_UTF_8_String
                         (H
                            .physicalLocation
                            .Value
                            .artifactLocation
                            .Value
                            .uri));

                  --  Get the Ada source this hint is about
                  Hint_Ada_Source_Id : constant SF_Id := File_Find (Hint_Path);

                  --  The same way, always get the hint source location
                  Hint_Region : region renames
                    H.physicalLocation.Value.region.Value;
                  Hint_Sloc   : constant Source_Location :=
                    (Line_Number (Hint_Region.startLine.Value),
                     Column_Number (Hint_Region.startColumn.Value));

                  --  Finally, create the location string for the hint
                  Hint_Location_String : constant String :=
                    (if Tool_Args.Full_Source_Locations.Get
                     then Hint_Path
                     else Simple_Name (Hint_Path))
                    & ":"
                    & Image (Hint_Sloc);
               begin
                  --  If the hint is about an Ada source file and its
                  --  related notification is an error, set the Ada source
                  --  status accordingly.
                  if Present (Hint_Ada_Source_Id)
                    and then Notif.level.Is_Set
                    and then Notif.level.Value = error
                  then
                     Set_Source_Status (Hint_Ada_Source_Id, Error_Detected);
                  end if;

                  --  Show the hint
                  Hint (Hint_Msg, Hint_Location_String);
               end;
            end loop;
         end;

         <<Next>>
      end loop;
   end Process_SARIF_Notifications;

   --------------------------
   -- Instantiations_Chain --
   --------------------------

   function Instantiations_Chain
     (Locations : SARIF.Types.threadFlowLocation_Vector) return String
   is
      use Ada.Strings.Unbounded;
      use SARIF.Types;
      use VSS.Strings.Conversions;

      Result : Unbounded_String;
   begin
      --  Build the chain from outermost to innermost, as specified in the
      --  SARIF convention.
      for I in 1 .. Locations.Length loop
         declare
            Phys : constant physicalLocation :=
              Locations (I).location.Value.physicalLocation.Value;

            Path : constant String :=
              URI_To_Path (To_UTF_8_String (Phys.artifactLocation.Value.uri));

            Location_String : constant String :=
              (if Tool_Args.Full_Source_Locations.Get
               then Path
               else Simple_Name (Path))
              & ":"
              & Sloc_Image
                  (Phys.region.Value.startLine.Value,
                   Phys.region.Value.startColumn.Value);
         begin
            if Result = Null_Unbounded_String then
               Set_Unbounded_String (Result, Location_String);
            else
               Insert (Result, 1, Location_String & " [");
               Append (Result, "]");
            end if;
         end;
      end loop;

      return "[instance at " & To_String (Result) & ']';
   end Instantiations_Chain;

   --------------------------------
   -- Parse_Gprbuild_Text_Output --
   --------------------------------

   procedure Parse_Gprbuild_Text_Output
     (Collector          : in out Diagnostic_Collector;
      File_Name          : String;
      Errors             : out Boolean;
      Forward_Unparsable : Boolean := True)
   is
      Line     : String (1 .. 1024);
      Line_Len : Natural;
      File     : File_Type;

      procedure Analyze_Line (Msg : String);
      --  Analyze one line containing a builder output. Insert the relevant
      --  messages into the diagnostics table.

      ------------------
      -- Analyze_Line --
      ------------------

      procedure Analyze_Line (Msg : String) is
         Matches      : Match_Array (0 .. 5);
         Sloc         : Source_Location;
         SF           : SF_Id;
         Kind         : Diagnostic_Kind := Rule_Violation;
         Message_Kind : Message_Kinds := Not_A_Message;

         Msg_Start : Natural;
         Msg_End   : Natural;

         procedure Unparsable_Line;
         --  Handle the current analyzed line as unparsable.

         ---------------------
         -- Unparsable_Line --
         ---------------------

         procedure Unparsable_Line is
         begin
            if Forward_Unparsable then
               Print (Msg);
            end if;
         end Unparsable_Line;

      begin
         --  Skip all empty lines
         if Msg'Last = 0 then
            return;
         end if;

         --  We assume the following format of the message:
         --    filename:line:column: <message body>
         --
         --  If this format is violated we display the line as unparsable.

         --  Try to match the diagnostic to extract information
         Match (Match_Diagnostic, Msg, Matches);
         if Matches (0) = No_Match then
            Unparsable_Line;
            return;
         end if;

         Msg_Start := Matches (5).First;
         Msg_End := Matches (5).Last;

         SF :=
           File_Find
             (Msg (Matches (1).First .. Matches (1).Last),
              Use_Short_Name => True);
         Sloc.Line :=
           Line_Number'Value (Msg (Matches (3).First .. Matches (3).Last));
         Sloc.Column :=
           Column_Number'Value (Msg (Matches (4).First .. Matches (4).Last));

         --  Handle internal warnings before any other kind of error, because
         --  they don't have an Ada source location
         --
         --  TODO: We want to refactor this logic and make the logic of
         --  handling internal errors more general.
         if Msg_End - Msg_Start > 22
           and then Msg (Msg_Start .. Msg_Start + 22)
                    = "warning: internal issue"
         then
            Warning (Msg (Msg_Start + 27 .. Msg_End));
            return;
         end if;

         --  Test if the provided sources is present and is not ignored
         if not Present (SF) or else Source_Info (SF) = Ignore_Unit then
            --  This diagnostic should be ignored
            return;
         end if;

         --  An error message has been emitted
         if Msg (Msg_Start .. Msg_Start + 6) = "error: " then
            Message_Kind := Error;

            if Msg_End - Msg_Start > 21
              and then Msg (Msg_Start + 7 .. Msg_Start + 20) = "internal issue"
            then
               Kind := Internal_Error;
            else
               Kind := Compiler_Error;
            end if;

            Errors := True;

         --  A warning has been emitted by gprbuild
         elsif Msg (Msg_Start .. Msg_Start + 8) = "warning: " then
            if Index (Msg (Msg_Start .. Msg_End), ": violation of restriction")
              /= 0
              or else Index
                        (Msg (Msg_Start .. Msg_End), "violates restriction")
                      /= 0
            then
               Message_Kind := Restriction;
            elsif Msg (Msg_Start + 9 .. Msg_Start + 19) = "cannot find" then
               Report_Missing_File
                 (Lkql_Checker.Source_Table.File_Name (SF),
                  Msg (Msg_Start + 21 .. Msg_End));
               return;
            else
               Message_Kind := Warning;
            end if;

         --  A style check violation has been emitted
         elsif Msg (Msg_Start .. Msg_Start + 6) = "(style)" then
            Message_Kind := Style;

         --  Ignore anything else
         else
            return;
         end if;

         --  Skip restriction message not coming from the config file
         if Message_Kind = Restriction
           and then Path_Index (Msg, Checker_Config_File.all) = 0
         then
            return;
         end if;

         --  Use File_Name to always use the same filename (including proper
         --  casing for case insensitive systems).
         Store_Diagnostic
           (Collector,
            Full_File_Name => Lkql_Checker.Source_Table.File_Name (SF),
            Sloc           => Sloc,
            Message        =>
              Adjust_Message (Msg (Msg_Start .. Msg_End), Message_Kind),
            Kind           => Kind,
            SF             => SF,
            Rule           =>
              (if Message_Kind = Error
               then No_Rule_Id
               else Get_Rule_Id (Message_Kind)));
      end Analyze_Line;

      --  Start of processing for Analyze_Output

   begin
      Errors := False;

      Open (File => File, Mode => In_File, Name => File_Name);

      while not End_Of_File (File) loop
         Get_Line (File, Line, Line_Len);

         if (Line_Len >= 24
             and then Line (1 .. 24) = "gnat1: bad -gnaty switch")
           or else (Line_Len > 29
                    and then Line (1 .. 29) = "gnat1: invalid switch: -gnatw")
         then
            Error ("wrong parameter specified for compiler-related rule:");
            Print (Line (1 .. Line_Len));
            Errors := True;
            Detected_Internal_Error := @ + 1;

         elsif Index (Line (1 .. Line_Len), "BUG DETECTED") /= 0 then
            --  If there is a bug box, we should skip the rest of
            --  processing to avoid storing some completely unmanageable
            --  (for diagnostics storage) diagnostics

            --  Skip the next two lines of the bug box

            Get_Line (File, Line, Line_Len);
            Get_Line (File, Line, Line_Len);

            --  Parse the "| Compiling <file>   |" line, if present

            Get_Line (File, Line, Line_Len);

            if Line (3 .. 12) = "Compiling " then
               declare
                  SF : constant SF_Id :=
                    File_Find
                      (Line
                         (13
                          .. Index_Non_Blank (Line, Line_Len - 1, Backward)),
                       Use_Short_Name => True);

               begin
                  if Is_Argument_Source (SF) then
                     Errors := True;
                     Store_Diagnostic
                       (Collector,
                        Full_File_Name => Source_Table.File_Name (SF),
                        Sloc           => (1, 1),
                        Message        =>
                          Adjust_Message ("fatal gprbuild error", Error),
                        Kind           => Internal_Error,
                        SF             => SF);
                  end if;
               end;
            end if;
         else
            Analyze_Line (Line (1 .. Line_Len));
         end if;
      end loop;

      Close (File);

   exception
      when Ex : others =>
         if Is_Open (File) then
            Close (File);
         end if;

         Error ("unknown bug detected when analyzing tool output:");
         Report_Unhandled_Exception (Ex);
         Errors := True;
   end Parse_Gprbuild_Text_Output;

   -------------------------------
   -- Parse_SARIF_Worker_Output --
   -------------------------------

   function Parse_SARIF_Worker_Output
     (Collector : in out Diagnostic_Collector; File_Name : String)
      return Boolean
   is
      use SARIF.Types;
      use VSS.Strings.Conversions;

      Root : SARIF.Types.Root;
   begin
      if not Load_SARIF_Root (File_Name, Root) then
         return False;
      end if;

      declare
         Run : SARIF.Types.run renames Root.runs (1);
      begin
         --  Process tool execution notifications
         if not Run.invocations.Is_Null and then Run.invocations.Length >= 1
         then
            Process_SARIF_Notifications
              (Collector,
               Run.invocations (1).toolExecutionNotifications,
               Detected_Internal_Error);
         end if;

         --  Process rule violations from SARIF results
         if not Run.results.Is_Null then
            for I in 1 .. Run.results.Length loop
               declare
                  Res : SARIF.Types.result renames Run.results (I);

                  --  Get the instance that has been violated
                  Instance : constant Rule_Instance_Access :=
                    Get_Instance (To_UTF_8_String (Res.ruleId));

                  --  Get the location of the violation
                  Phys     : constant SARIF.Types.physicalLocation :=
                    Res.locations (1).physicalLocation.Value;
                  Path     : constant String :=
                    URI_To_Path
                      (To_UTF_8_String (Phys.artifactLocation.Value.uri));
                  SF       : constant SF_Id := File_Find (Path);
                  Sloc     : constant Source_Location :=
                    (Line_Number (Phys.region.Value.startLine.Value),
                     Column_Number (Phys.region.Value.startColumn.Value));
                  Auto_Fix : constant Optional_Auto_Fix :=
                    (if not Res.fixes.Is_Null and then Res.fixes.Length >= 1
                     then (Is_Set => True, Value => Res.fixes (1))
                     else (Is_Set => False));
               begin
                  if Instance /= null and then Present (SF) then
                     Store_Diagnostic
                       (Collector,
                        Full_File_Name =>
                          Lkql_Checker.Source_Table.File_Name (SF),
                        Message        =>
                          To_UTF_8_String (Res.message.text)
                          & (if Tool_Args.Show_Instantiation_Chain.Get
                               and then Res.codeFlows.Length = 1
                               and then Res.codeFlows (1).threadFlows.Length
                                        = 1
                             then
                               ' '
                               & Instantiations_Chain
                                   (Res.codeFlows (1).threadFlows (1)
                                      .locations)
                             else ""),
                        Sloc           => Sloc,
                        Kind           => Rule_Violation,
                        SF             => SF,
                        Rule           => Instance.Rule,
                        Instance       => Instance,
                        Auto_Fix       => Auto_Fix);
                  end if;
               end;
            end loop;
         end if;
      end;

      --  Return the success
      return True;
   end Parse_SARIF_Worker_Output;

   ----------------
   -- Annotation --
   ----------------

   function Annotation
     (Message_Kind : Message_Kinds; Parameter : String) return String is
   begin
      case Message_Kind is
         when Not_A_Message =>
            pragma Assert (False);
            return "";

         when Warning       =>
            if Parameter = "" then
               return " [warnings]";
            elsif Warning_To_Instance.Contains (Parameter)
              and then Warning_To_Instance (Parameter) /= "warnings"
            then
               return
                 " ["
                 & Warning_To_Instance (Parameter)
                 & "|warnings:"
                 & Parameter
                 & "]";
            else
               return " [warnings:" & Parameter & "]";
            end if;

         when Style         =>
            if Parameter = "" then
               return " [style_checks]";
            elsif Style_To_Instance.Contains (Parameter)
              and then Style_To_Instance (Parameter) /= "style_checks"
            then
               return
                 " ["
                 & Style_To_Instance (Parameter)
                 & "|style_checks:"
                 & Parameter
                 & "]";
            else
               return " [style_checks:" & Parameter & "]";
            end if;

         when Restriction   =>
            if Restriction_To_Instance.Contains (Parameter)
              and then Restriction_To_Instance (Parameter) /= "restrictions"
            then
               return
                 " [" & Restriction_To_Instance (Parameter) & "|restrictions]";
            else
               return " [restrictions]";
            end if;

         when Error         =>
            return " [errors]";
      end case;
   end Annotation;

   -------------------------------------
   -- Create_Restriction_Pragmas_File --
   -------------------------------------

   procedure Create_Restriction_Pragmas_File is
      use Ada.Strings.Unbounded;

      Contents : Unbounded_String;

      procedure Add_Line (Line : String);
      --  Add Line to Contents, and append a LF character

      --------------
      -- Add_Line --
      --------------

      procedure Add_Line (Line : String) is
      begin
         Append (Contents, Line);
         Append (Contents, [ASCII.LF]);
      end Add_Line;

   begin
      --  Create the contents of the file in memory first and then if the file
      --  already exists, compare its contents and do nothing if the contents
      --  are the same to avoid changing the file's timestamp and trigger
      --  spurious recompilations.

      Add_Line ("pragma Warnings (Off, ""[enabled by default]"");");

      for R in All_Restrictions loop
         if Restriction_Setting (R).Active then
            if R in All_Boolean_Restrictions then
               Add_Line ("pragma Restriction_Warnings (" & R'Img & ");");
            else
               for J in Restriction_Setting (R).Param.Iterate loop
                  Append (Contents, "pragma Restriction_Warnings (");
                  Append (Contents, R'Img);
                  Append (Contents, " =>" & Restriction_Setting (R).Param (J));
                  Add_Line (");");
               end loop;
            end if;
         end if;
      end loop;

      for R in Special_Restriction_Setting'Range loop
         if Special_Restriction_Setting (R) then
            case R is
               when No_Dependence              =>
                  Forbidden_Units_Dictionary.Reset_Iterator;

                  while not Forbidden_Units_Dictionary.Done loop
                     Append
                       (Contents,
                        "pragma Restriction_Warnings (No_Dependence => ");
                     Add_Line (Forbidden_Units_Dictionary.Next_Entry & ");");
                  end loop;

               when No_Use_Of_Entity           =>
                  Forbidden_Entities_Dictionary.Reset_Iterator;

                  while not Forbidden_Entities_Dictionary.Done loop
                     Append
                       (Contents,
                        "pragma Restriction_Warnings (No_Use_Of_Entity => ");
                     Add_Line
                       (Forbidden_Entities_Dictionary.Next_Entry & ");");
                  end loop;

               when No_Specification_Of_Aspect =>
                  Forbidden_Aspects_Dictionary.Reset_Iterator;

                  while not Forbidden_Aspects_Dictionary.Done loop
                     Append
                       (Contents,
                        "pragma Restriction_Warnings "
                        & "(No_Specification_Of_Aspect => ");
                     Add_Line (Forbidden_Aspects_Dictionary.Next_Entry & ");");
                  end loop;
            end case;
         end if;
      end loop;

      declare
         Config_File  : constant Virtual_File :=
           Create (+Checker_Config_File.all);
         File         : Writable_File;
         New_Contents : constant String := To_String (Contents);

      begin
         if Is_Regular_File (Config_File)
           and then Read_File (Config_File).To_String = New_Contents
         then
            --  Nothing more to do: we don't want to change the timestamp
            --  of the configuration file.

            return;
         end if;

         File := Write_File (Config_File);
         Write (File, New_Contents);
         Close (File);
      end;
   end Create_Restriction_Pragmas_File;

   -----------------
   -- Get_Rule_Id --
   -----------------

   function Get_Rule_Id (Check : Message_Kinds) return Rule_Id is
   begin
      case Check is
         when Not_A_Message | Error =>
            pragma Assert (False);
            return No_Rule_Id;

         when Warning               =>
            return Warnings_Id;

         when Style                 =>
            return Style_Checks_Id;

         when Restriction           =>
            return Restrictions_Id;
      end case;
   end Get_Rule_Id;

   ----------------
   -- Path_Index --
   ----------------

   function Path_Index (Source, Pattern : String) return Integer is
      Case_Sensitive : constant Boolean :=
        GNAT.OS_Lib.Directory_Separator /= '\';
   begin
      if Case_Sensitive then
         return Index (Source, Pattern);
      else
         declare
            Offset : constant Integer :=
              Index (To_Lower (Source), To_Lower (Pattern));
         begin
            if Offset /= 0 then
               return Source'First + Offset - 1;
            else
               return 0;
            end if;
         end;
      end if;
   end Path_Index;

   ----------------------
   -- Get_Style_Option --
   ----------------------

   function Get_Style_Option return String is
   begin
      return Style_Options_String.all;
   end Get_Style_Option;

   ------------------------
   -- Get_Warning_Option --
   ------------------------

   function Get_Warning_Option return String is
   begin
      return Warning_Options_String.all;
   end Get_Warning_Option;

   ------------------------
   -- Get_Restriction_Id --
   ------------------------

   procedure Get_Restriction_Id
     (Restriction_Name : String;
      R_Id             : in out Restriction_Id;
      Special_R_Id     : in out Special_Restriction_Id) is
   begin
      begin
         R_Id := Restriction_Id'Value (Restriction_Name);
      exception
         when Constraint_Error =>
            R_Id := Not_A_Restriction_Id;
      end;

      if R_Id = Not_A_Restriction_Id then
         begin
            Special_R_Id := Special_Restriction_Id'Value (Restriction_Name);
         exception
            when Constraint_Error =>
               Special_R_Id := Not_A_Special_Restriction_Id;
         end;
      end if;
   end Get_Restriction_Id;

   ----------------------------------
   -- Needs_Parameter_In_Exemption --
   ----------------------------------

   function Needs_Parameter_In_Exemption
     (R : Restriction_Id; SR : Special_Restriction_Id) return Boolean is
   begin
      if SR in All_Special_Parameter_Restrictions then
         return True;
      elsif R in All_Parameter_Restrictions then

         --  Not all the restrictions from All_Parameter_Restrictions require
         --  restriction parameter in parametric exemptions

         return R not in Integer_Parameter_Restrictions;

      else
         return False;
      end if;
   end Needs_Parameter_In_Exemption;

   ---------------------------
   -- Is_Restriction_Active --
   ---------------------------

   function Is_Restriction_Active (Restriction_Name : String) return Boolean is
      R_Id         : Restriction_Id := Not_A_Restriction_Id;
      Special_R_Id : Special_Restriction_Id := Not_A_Special_Restriction_Id;
   begin
      Get_Restriction_Id (Restriction_Name, R_Id, Special_R_Id);
      if R_Id /= Not_A_Restriction_Id then
         return Restriction_Setting (R_Id).Active;
      elsif Special_R_Id /= Not_A_Special_Restriction_Id then
         return Special_Restriction_Setting (Special_R_Id);
      end if;
      return False;
   end Is_Restriction_Active;

   ----------------------------------
   -- Is_Restriction_Exemption_Par --
   ----------------------------------

   function Is_Restriction_Exemption_Par (Par : String) return Boolean is
      Result        : Boolean := False;
      Arrow_Idx     : constant Natural := Index (Par, "=>");
      Rest_Name_End : Natural := Par'Last;
      Par_Start     : constant Positive := Par'First;
      R_Id          : Restriction_Id := Not_A_Restriction_Id;
      Special_R_Id  : Special_Restriction_Id := Not_A_Special_Restriction_Id;

   begin
      if Arrow_Idx /= 0 then
         Rest_Name_End := Arrow_Idx - 1;
      end if;

      Get_Restriction_Id
        (Par (Par_Start .. Rest_Name_End), R_Id, Special_R_Id);

      if R_Id /= Not_A_Restriction_Id
        or else Special_R_Id /= Not_A_Special_Restriction_Id
      then
         if Arrow_Idx /= 0 then
            Result := Needs_Parameter_In_Exemption (R_Id, Special_R_Id);
         else
            Result := not Needs_Parameter_In_Exemption (R_Id, Special_R_Id);
         end if;
      end if;

      return Result;
   end Is_Restriction_Exemption_Par;

   ----------------------------
   -- Is_Style_Exemption_Par --
   ----------------------------

   function Is_Style_Exemption_Par (Par : String) return Boolean is
   begin
      --  We consider any string that can be used as a parameter of '-gnaty'
      --  option as allowed exemption parameter, except for +/- which is not
      --  supported.

      for J in Par'Range loop
         if Par (J) not in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' then
            return False;
         end if;
      end loop;

      return True;
   end Is_Style_Exemption_Par;

   ------------------------------
   -- Is_Warning_Exemption_Par --
   ------------------------------

   function Is_Warning_Exemption_Par (Par : String) return Boolean is
      Last_Idx : constant Positive := Par'Last;
      Result   : Boolean := True;
   begin
      --  We consider any string that can be used as a parameter of '-gnatw'
      --  option as allowed exemption parameter

      for J in Par'Range loop
         if Par (J) not in '.' | '_' | 'a' .. 'z' | 'A' .. 'Z' then
            Result := False;
            exit;
         end if;

         if Par (J) in '.' | '_'
           and then (J = Last_Idx or else not Is_Letter (Par (J + 1)))
         then
            Result := False;
            exit;
         end if;
      end loop;

      return Result;
   end Is_Warning_Exemption_Par;

   -----------------------------
   -- Active_Restriction_List --
   -----------------------------

   function Active_Restrictions_List
     (Separator : String; Elem_Prefix : String; Elem_Postfix : String)
      return String
   is
      use Ada.Strings.Unbounded;

      Res        : Unbounded_String;
      First_Elem : Boolean := True;

      procedure Append_Elem (Elem : String);
      --  Append an element in the result, formatted as required

      procedure Append_Elem (Elem : String) is
      begin
         if First_Elem then
            First_Elem := False;
         else
            Append (Res, Separator);
         end if;
         Append (Res, Elem_Prefix);
         Append (Res, Elem);
         Append (Res, Elem_Postfix);
      end Append_Elem;

   begin
      for R in Restriction_Setting'Range loop
         if Restriction_Setting (R).Active then
            if R in All_Boolean_Restrictions then
               Append_Elem (To_Mixed (R'Img));
            else
               for J in Restriction_Setting (R).Param.Iterate loop
                  Append_Elem
                    (To_Mixed (R'Img)
                     & " => "
                     & Restriction_Setting (R).Param (J));
               end loop;
            end if;
         end if;
      end loop;

      for R in Special_Restriction_Setting'Range loop
         if Special_Restriction_Setting (R) then
            case R is
               when No_Dependence              =>
                  Forbidden_Units_Dictionary.Reset_Iterator;
                  while not Forbidden_Units_Dictionary.Done loop
                     Append_Elem
                       ("No_Dependence => "
                        & Forbidden_Units_Dictionary.Next_Entry);
                  end loop;

               when No_Use_Of_Entity           =>
                  Forbidden_Entities_Dictionary.Reset_Iterator;
                  while not Forbidden_Entities_Dictionary.Done loop
                     Append_Elem
                       ("No_Use_Of_Entity => "
                        & Forbidden_Entities_Dictionary.Next_Entry);
                  end loop;

               when No_Specification_Of_Aspect =>
                  Forbidden_Aspects_Dictionary.Reset_Iterator;
                  while not Forbidden_Aspects_Dictionary.Done loop
                     Append_Elem
                       ("No_Specification_Of_Aspect => "
                        & Forbidden_Aspects_Dictionary.Next_Entry);
                  end loop;
            end case;
         end if;
      end loop;

      return To_String (Res);
   end Active_Restrictions_List;

   ---------------------------------------
   -- Print_Active_Restrictions_To_File --
   ---------------------------------------

   procedure Print_Active_Restrictions_To_File (Rule_File : File_Type) is
   begin
      Put_Line
        (Rule_File,
         Active_Restrictions_List
           (Separator    => [ASCII.LF],
            Elem_Prefix  => "+RRestrictions : ",
            Elem_Postfix => ""));
   end Print_Active_Restrictions_To_File;

   -------------------------------
   -- Process_Restriction_Param --
   -------------------------------
   procedure Process_Restriction_Param
     (Parameter : String; Instance : Rule_Instance_Access)
   is
      Param        : constant String := Trim (Parameter, Both);
      First_Idx    : constant Natural := Param'First;
      I_Name       : constant String := Instance_Name (Instance.all);
      Last_Idx     : Natural := Param'Last;
      Arg_Present  : Boolean := False;
      R_Id         : Restriction_Id := Not_A_Restriction_Id;
      Special_R_Id : Special_Restriction_Id := Not_A_Special_Restriction_Id;
      R_Val        : Option_Parameter;

      Success : Boolean;
      Cursor  : String_Maps.Cursor;
   begin
      --  Param should have the format
      --
      --   restriction_parameter_identifier[ => restriction_parameter_argument]
      --
      --  We assume that it can be spaces around '=>'

      --  First, try to define the restriction name.

      for J in First_Idx + 1 .. Last_Idx loop
         if Param (J) = ' ' or else Param (J) = '=' then
            Last_Idx := J - 1;
            exit;
         end if;
      end loop;

      declare
         Rest_Name       : constant String := Param (First_Idx .. Last_Idx);
         Lower_Rest_Name : constant String := To_Lower (Rest_Name);
      begin
         Get_Restriction_Id (Rest_Name, R_Id, Special_R_Id);

         if R_Id = Not_A_Restriction_Id
           and then Special_R_Id = Not_A_Special_Restriction_Id
         then
            Instance.Error
              ("wrong restriction identifier : " & Rest_Name & ", ignored");
            Bad_Rule_Detected := True;
            return;
         end if;

         --  Add the restriction lowered name as a tag associated to the
         --  current instance, if it is an alias.
         Restriction_To_Instance.Insert
           (Lower_Rest_Name, I_Name, Cursor, Success);
         if not Success and then Restriction_To_Instance (Cursor) /= I_Name
         then
            Instance.Error
              ("cannot enable the same restriction in different rule "
               & "instances: "
               & Rest_Name);
            Bad_Rule_Detected := True;
            return;
         end if;
      end;

      --  Check if we have a restriction_parameter_argument, and if we do,
      --  set First_Idx to the first character after '=>'
      for J in Last_Idx + 1 .. Param'Last - 2 loop
         if Param (J) = '=' then
            if J <= Param'Last - 2 and then Param (J + 1) = '>' then
               Arg_Present := True;
               Last_Idx := J + 2;
               exit;

            else
               Instance.Error
                 ("wrong structure of restriction rule parameter "
                  & Param
                  & ", ignored");
               Bad_Rule_Detected := True;

               return;
            end if;
         end if;
      end loop;

      if R_Id in All_Boolean_Restrictions then

         if Arg_Present then
            Instance.Error
              ("RESTRICTIONS rule parameter: "
               & Param
               & " can not contain expression, ignored");
            Bad_Rule_Detected := True;
         else
            Restriction_Setting (R_Id).Active := True;
         end if;

      elsif R_Id /= Not_A_Restriction_Id then

         if not Arg_Present then
            Instance.Error
              ("RESTRICTIONS rule parameter: "
               & Param
               & " should contain an expression, ignored");
            Bad_Rule_Detected := True;

            return;
         else
            if R_Id in Integer_Parameter_Restrictions then
               begin
                  R_Val :=
                    Option_Parameter'Value
                      (Trim (Param (Last_Idx .. Param'Last), Both));

                  if not Restriction_Setting (R_Id).Param.Is_Empty
                    and then Tool_Args.Check_Redefinition.Get
                  then
                     Restriction_Setting (R_Id).Param.Clear;
                     Last_Idx := Index (Param, "=", Backward) - 1;

                     for J in reverse First_Idx .. Last_Idx loop
                        if Param (J) /= ' ' then
                           Last_Idx := J;
                           exit;
                        end if;
                     end loop;

                     Instance.Error
                       ("expression for RESTRICTIONS rule parameter: "
                        & Param (First_Idx .. Last_Idx)
                        & " is specified more than once");
                     Rule_Option_Problem_Detected := True;
                  end if;

                  Restriction_Setting (R_Id).Param.Append (R_Val'Img);
               exception
                  when Constraint_Error =>
                     Instance.Error
                       ("wrong restriction parameter expression in "
                        & Param
                        & ", ignored");
                     Bad_Rule_Detected := True;

                     return;
               end;
            else
               --  No check is made for the moment for non-integer restriction
               --  parameters:

               Restriction_Setting (R_Id).Param.Append
                 (Trim (Param (Last_Idx .. Param'Last), Both));
            end if;
         end if;

         Restriction_Setting (R_Id).Active := True;

      else
         --  If we are here, R_Id = Not_A_Restriction_Id, therefore
         --  Special_R_Id /= Not_A_Special_Restriction_Id

         case Special_R_Id is
            when No_Dependence                =>
               if not Arg_Present then
                  Instance.Error
                    ("Restrictions rule parameter: "
                     & Param
                     & " should contain a unit name, ignored");
                  Bad_Rule_Detected := True;

                  return;
               end if;

               Special_Restriction_Setting (Special_R_Id) := True;
               Forbidden_Units_Dictionary.Add_To_Dictionary
                 (Trim (Param (Last_Idx .. Param'Last), Both));

            when No_Use_Of_Entity             =>
               if not Arg_Present then
                  Instance.Error
                    ("Restrictions rule parameter: "
                     & Param
                     & " should contain an entity name, ignored");
                  Bad_Rule_Detected := True;

                  return;
               end if;

               Special_Restriction_Setting (Special_R_Id) := True;
               Forbidden_Entities_Dictionary.Add_To_Dictionary
                 (Trim (Param (Last_Idx .. Param'Last), Both));

            when No_Specification_Of_Aspect   =>
               if not Arg_Present then
                  Instance.Error
                    ("Restrictions rule parameter: "
                     & Param
                     & " should contain an aspect name, ignored");
                  Bad_Rule_Detected := True;

                  return;
               end if;

               Special_Restriction_Setting (Special_R_Id) := True;
               Forbidden_Aspects_Dictionary.Add_To_Dictionary
                 (Trim (Param (Last_Idx .. Param'Last), Both));

            when Not_A_Special_Restriction_Id =>
               pragma Assert (False);
         end case;
      end if;

      --  Check if a warning about restrictions that should be checked at
      --  compile time instead of coding standard should be issued (these
      --  restrictions need information that does not exist in the trees
      --  created for ASIS)

      if R_Id
         in No_Implicit_Dynamic_Code
          | No_Elaboration_Code
          | No_Implicit_Heap_Allocations
          | No_Implicit_Task_Allocations
          | No_Implicit_Protected_Object_Allocations
          | No_Secondary_Stack
          | No_Implicit_Conditionals
          | No_Implicit_Loops
          | No_Default_Initialization
          | Static_Dispatch_Tables
          | No_Exception_Propagation
      then
         Instance.Warning
           ("restriction "
            & To_Mixed (R_Id'Img)
            & " ignored - only fully effective during code generation");

         Restriction_Setting (R_Id).Active := False;
      end if;

      --  Check if a warning about (potentially) statically uncheckable
      --  restriction should be issued

      if R_Id
         in No_Standard_Allocators_After_Elaboration
          | Max_Entry_Queue_Length
          | Max_Storage_At_Blocking
          | Max_Tasks
          | No_Task_Termination
          | No_Entry_Queue
          | No_Reentrancy
      then
         Instance.Warning
           ("restriction "
            & To_Mixed (R_Id'Img)
            & " ignored - cannot be checked statically");

         Restriction_Setting (R_Id).Active := False;

      elsif R_Id = No_Recursion then
         Instance.Warning
           ("restriction No_Recursion ignored (cannot be checked statically), "
            & "use rule Recursive_Subprograms instead");

         Restriction_Setting (R_Id).Active := False;

      elsif R_Id = Max_Asynchronous_Select_Nesting and then R_Val /= 0 then
         Instance.Warning
           ("restriction Max_Asynchronous_Select_Nesting ignored - "
            & "cannot be checked statically if parameter is not 0");
         Restriction_Setting (R_Id).Active := False;
      end if;
   end Process_Restriction_Param;

   --------------------------
   -- Disable_Restrictions --
   --------------------------

   procedure Disable_Restrictions is
   begin
      for J in Restriction_Setting'Range loop
         Restriction_Setting (J).Active := False;
         Restriction_Setting (J).Param.Clear;
      end loop;

      for J in Special_Restriction_Setting'Range loop
         Special_Restriction_Setting (J) := False;
      end loop;
   end Disable_Restrictions;

   -------------------------------
   -- Process_Style_Check_Param --
   -------------------------------

   procedure Process_Style_Check_Param
     (Param : String; Instance : Rule_Instance_Access)
   is
      Name : constant String := Instance_Name (Instance.all);
      C    : Character;
      I    : Integer;

      Success : Boolean;
      Cursor  : String_Maps.Cursor;
   begin
      --  Special arguments "all_checks" enables all style checks
      if Param = "all_checks" then
         for C of String'("0aAbcefhiklmnprst") loop
            Style_To_Instance.Include ([C], Name);
         end loop;

      --  Else, process the argument as a sequence of "gnaty" parameters.

      else
         I := Param'First;
         while I <= Param'Last loop
            C := Param (I);
            case C is
               --  -gnaty[1-9] is represented by "0"

               when '1' .. '9' =>
                  C := '0';

               --  -gnatyLxx and -gnatyMxxx are represented respectively by
               --  "L" and "M". Skip all digits directly after the flag.

               when 'L' | 'M'  =>
                  while I < Param'Last and then Param (I + 1) in '0' .. '9'
                  loop
                     I := I + 1;
                  end loop;

               when others     =>
                  null;
            end case;

            Style_To_Instance.Insert ([C], Name, Cursor, Success);
            if not Success and then Style_To_Instance (Cursor) /= Name then
               Instance.Error
                 ("cannot enable the same style check in different rule "
                  & "instances: "
                  & C);
               Bad_Rule_Detected := True;
               return;
            end if;

            I := I + 1;
         end loop;
      end if;

      if To_Lower (Param) = "all_checks" then
         Process_Style_Options ("y");
      else
         Process_Style_Options (Param);
      end if;
   end Process_Style_Check_Param;

   -------------------
   -- Spawn_Process --
   -------------------

   function Spawn_Process
     (Executable_Name : String;
      Args            : String_Vector;
      Stdout_File     : String;
      Stderr_File     : String := "") return Process_Handle
   is
      package FS renames GNATCOLL.OS.FS;
      use type FS.File_Descriptor;

      Process_Args : GNATCOLL.OS.Process.Argument_List;
      Stdout_FD    : constant FS.File_Descriptor :=
        FS.Open (Stdout_File, FS.Write_Mode);
      Stderr_FD    : constant FS.File_Descriptor :=
        (if Stderr_File = ""
         then FS.To_Stdout
         else FS.Open (Stderr_File, FS.Write_Mode));
      Handle       : Process_Handle;
   begin
      --  Fill the argument list, the executable name being its first element
      Process_Args.Append (Executable_Name);
      for Arg of Args loop
         Process_Args.Append (Arg);
      end loop;

      --  Call the process, redirecting its stdout/stderr to the given files
      Handle :=
        Start (Args => Process_Args, Stdout => Stdout_FD, Stderr => Stderr_FD);

      --  Close our copy of the output file descriptors: the child process
      --  keeps its own through the duplication done while spawning it.
      FS.Close (Stdout_FD);
      if Stderr_FD /= FS.To_Stdout then
         FS.Close (Stderr_FD);
      end if;

      --  Finally return the process handle
      return Handle;
   end Spawn_Process;

   ----------------
   -- Spawn_LKQL --
   ----------------

   function Spawn_LKQL
     (Rule_File, Source_File, Output_File : String; Parse_Rule_File : Boolean)
      return Process_Handle
   is
      use Ada.Strings.Unbounded;

      Handle        : Process_Handle;
      Split_Command : constant String_Vector := Split (Worker_Name, ' ');
      Worker        : GNAT.OS_Lib.String_Access := null;
      Args          : String_Vector;
   begin
      --  Split the worker command into the name of the executable plus its
      --  arguments. We do that because the call to Spawn_Process expects the
      --  full path to the executable and the list of arguments as separate
      --  arguments.
      for Arg of Split_Command loop
         if Worker = null then
            Worker := Locate_Exec_On_Path (Arg);
         else
            Args.Append (Arg);
         end if;
      end loop;

      --  Test if the worker executable exists
      if Worker = null then
         Error
           ("cannot locate the worker executable: " & Base_Name (Worker_Name));
         raise Fatal_Error;
      end if;

      --  Pass LKQL specific options
      if Tool_Args.Verbose.Get then
         Args.Append ("--verbosity=INFO");
      end if;

      if Tool_Args.Debug_Mode.Get then
         Args.Append ("-d");
      end if;

      for Dir of Tool_Args.Rules_Dirs.Get loop
         Args.Append ("--rules-dir=" & To_String (Dir));
      end loop;

      if Source_File /= "" then
         Args.Append ("--files-from=" & Source_File);
      end if;

      if Parse_Rule_File then
         Args.Append ("--parse-lkql-config=" & Rule_File);
      else
         Args.Append ("--rules-from=" & Rule_File);
      end if;

      if Tool_Args.Show_Instantiation_Chain.Get then
         Args.Append ("--report-instantiation-chain");
      end if;

      if Tool_Args.Emit_Fixes.Get and then Tool_Args.SARIF_Report_Enabled then
         Args.Append ("--emit-fixes");
      end if;

      if Tool_Args.Disable_Formatting.Get and then Tool_Args.Emit_Fixes.Get
      then
         Args.Append ("--disable-formatting");
      end if;

      --  Pass GPR options
      Checker_Prj.Get_Cli_Options (Args);

      if GPR_Args.Aggregated_Project then
         Args.Append ("-A" & To_String (GPR_Args.Aggregate_Subproject.Get));
      end if;

      --  Log the spawned command for debug purposes
      if Tool_Args.Debug_Mode.Get then
         --  For testing purposes, we don't want to put the full path to the
         --  worker command, if it is a full path. We just want the base name.
         Put (Base_Name (Worker.all));
         for Arg of Args loop
            Put (" " & Arg);
         end loop;
         New_Line;
      end if;

      --  Call the LKQL executable and return the process handle
      Handle := Spawn_Process (Worker.all, Args, Output_File);
      Free (Worker);
      return Handle;
   end Spawn_LKQL;

   ---------------------------
   -- Process_Style_Options --
   ---------------------------

   procedure Process_Style_Options (Param : String) is
      Options : constant String := Style_Options_String.all;
   begin
      Use_gnaty_Option := True;
      Free (Style_Options_String);

      --  If the previous option is using a number and Param also starts with
      --  a number, we cannot concatenate them, so split the options.

      if Options'Length /= 0
        and then Options (Options'Last) in '0' .. '9'
        and then Param (Param'First) in '0' .. '9'
      then
         Style_Options_String := new String'(Options & " -gnaty" & Param);
      else
         Style_Options_String := new String'(Options & Param);
      end if;
   end Process_Style_Options;

   --------------------------
   -- Disable_Style_Checks --
   --------------------------

   procedure Disable_Style_Checks is
   begin
      Use_gnaty_Option := False;
      Free (Style_Options_String);
      Style_Options_String := new String'("-gnaty");
   end Disable_Style_Checks;

   ---------------------------
   -- Process_Warning_Param --
   ---------------------------

   procedure Process_Warning_Param
     (Param : String; Instance : Rule_Instance_Access)
   is
      New_Options : constant String := Warning_Options_String.all & Param;
      Name        : constant String := Instance_Name (Instance.all);
      C           : Character;
      I           : Integer;
      J           : Integer;

      Success : Boolean;
      Cursor  : String_Maps.Cursor;
   begin
      --  Checking for 'e' and 's' that should not be supplied for the
      --  Warnings rule.

      for J in Param'Range loop
         if Param (J) in 'e' | 's'
           and then (J = Param'First or else Param (J - 1) not in '.' | '_')
         then
            Instance.Error
              ("Warnings rule cannot have "
               & Param (J)
               & " parameter, parameter string "
               & Param
               & " ignored");
            Bad_Rule_Detected := True;

            return;
         end if;
      end loop;

      --  If the current instance has an alias name, add it to the tags map
      I := Param'First;
      while I <= Param'Last loop
         C := Param (I);
         J := I;

         --  If the parameter starts by "_" or ".", it has two characters
         if C in '.' | '_' then
            J := J + 1;
         end if;

         Warning_To_Instance.Insert (Param (I .. J), Name, Cursor, Success);
         if not Success and then Warning_To_Instance (Cursor) /= Name then
            Instance.Error
              ("cannot enable the same warning in different rule instances: "
               & Param (I .. J));
            Bad_Rule_Detected := True;
            return;
         end if;

         I := J + 1;
      end loop;

      Use_gnatw_Option := True;
      Free (Warning_Options_String);
      Warning_Options_String := new String'(New_Options);
   end Process_Warning_Param;

   ----------------------
   -- Disable_Warnings --
   ----------------------

   procedure Disable_Warnings is
   begin
      Use_gnatw_Option := False;
      Free (Warning_Options_String);
      Warning_Options_String := new String'("-gnatw");
   end Disable_Warnings;

   --------------------------------
   -- Restriction_Rule_parameter --
   --------------------------------

   function Restriction_Rule_Parameter (Diag : String) return String is
      R_Name_Start : Natural := 0;
      R_Name_End   : Natural;
      Par_End      : Natural;
      Sep_Idx      : Natural;
      R_Id         : Restriction_Id := Not_A_Restriction_Id;
      Special_R_Id : Special_Restriction_Id := Not_A_Special_Restriction_Id;

   begin
      --  Get the position of the restriction name in the diagnostic
      R_Name_Start := Index (Diag, "of restriction ");
      if R_Name_Start /= 0 then
         R_Name_Start := @ + 16;
         R_Name_End := Index (Diag (R_Name_Start .. Diag'Last), """") - 1;
         Sep_Idx := Index (Diag (R_Name_Start .. Diag'Last), "=");

         if Sep_Idx /= 0 then
            Par_End := R_Name_End;
            R_Name_End := Sep_Idx - 1;
            while R_Name_End > R_Name_Start and then Diag (R_Name_End) = ' '
            loop
               R_Name_End := @ - 1;
            end loop;
         end if;

      else
         R_Name_Start := Index (Diag, "violates restriction ");
         if R_Name_Start /= 0 then
            R_Name_Start := @ + 21;
            R_Name_End := Index (Diag (R_Name_Start .. Diag'Last), " at");
            if R_Name_End /= 0 then
               R_Name_End := @ - 1;
            else
               R_Name_End := Index (Diag (R_Name_Start .. Diag'Last), " [");
               if R_Name_End /= 0 then
                  R_Name_End := @ - 1;
               else
                  R_Name_End := Diag'Last;
               end if;
            end if;
            Par_End := R_Name_End;
         end if;

      end if;
      pragma Assert (R_Name_Start /= 0);
      pragma Assert (R_Name_End > R_Name_Start);

      Get_Restriction_Id
        (Diag (R_Name_Start .. R_Name_End), R_Id, Special_R_Id);

      if Sep_Idx /= 0
        and then Needs_Parameter_In_Exemption (R_Id, Special_R_Id)
      then
         return To_Lower (Remove_Spaces (Diag (R_Name_Start .. Par_End)));
      else
         return To_Lower (Diag (R_Name_Start .. R_Name_End));
      end if;
   end Restriction_Rule_Parameter;

   --------------------------------
   -- Should_Use_Codepeer_Target --
   --------------------------------

   function Should_Use_Codepeer_Target return Boolean is
      use Ada.Containers;
   begin
      return
        Available_Targets.Length = 1
        and then (Available_Targets.Contains ("gnatsas")
                  or else Available_Targets.Contains ("codepeer"));
   end Should_Use_Codepeer_Target;

   -------------------
   -- GPRbuild_Exec --
   -------------------

   function GPRbuild_Exec return String is
   begin
      if Checker_Prj.Target = "gnatsas" or else Checker_Prj.Target = "codepeer"
      then
         return "codepeer-gprbuild";
      else
         return "gprbuild";
      end if;
   end GPRbuild_Exec;

   -------------------------
   -- Set_Compiler_Checks --
   -------------------------

   procedure Set_Compiler_Checks is
   begin
      --  Check_Restrictions

      for J in Restriction_Setting'Range loop
         if Restriction_Setting (J).Active then
            Check_Restrictions := True;
            exit;
         end if;
      end loop;

      if not Check_Restrictions then
         for J in Special_Restriction_Setting'Range loop
            if Special_Restriction_Setting (J) then
               Check_Restrictions := True;
               exit;
            end if;
         end loop;
      end if;
   end Set_Compiler_Checks;

   --------------------------
   -- Spawn_Checker_Worker --
   --------------------------

   function Spawn_Checker_Worker
     (Rule_File, Msg_File, Source_File : String) return Process_Handle is
   begin
      return
        Spawn_LKQL
          (Rule_File, Source_File, Msg_File, Parse_Rule_File => False);
   end Spawn_Checker_Worker;

   -----------------------------------
   -- Spawn_LKQL_Rule_Config_Parser --
   -----------------------------------

   function Spawn_LKQL_Rule_File_Parser
     (LKQL_RF_Name, Result_File : String) return Process_Handle is
   begin
      return
        Spawn_LKQL (LKQL_RF_Name, "", Result_File, Parse_Rule_File => True);
   end Spawn_LKQL_Rule_File_Parser;

   --------------------
   -- Spawn_GPRbuild --
   --------------------

   function Spawn_GPRbuild (Output_File : String) return Process_Handle is
      use Ada.Strings.Unbounded;

      Handle      : Process_Handle;
      GPRbuild    : GNAT.OS_Lib.String_Access :=
        Locate_Exec_On_Path (GPRbuild_Exec);
      Last_Source : constant SF_Id := Last_Argument_Source;
      Args        : String_Vector;
   begin
      if GPRbuild = null then
         Error ("cannot locate gprbuild executable");
         raise Fatal_Error;
      end if;

      --  Add compiler options
      Args.Append ("-c");
      Args.Append ("-s");
      Args.Append ("-k");
      Args.Append ("-q");
      Args.Append ("--no-object-check");
      Args.Append ("--complete-output");
      Args.Append ("--restricted-to-languages=ada");

      if Tool_Args.Jobs.Get > 1 then
         Args.Append ("-j" & Image (Tool_Args.Jobs.Get));
      end if;

      --  Add GPR options
      Checker_Prj.Get_Cli_Options (Args);

      --  If files are specified explicitly, only compile these files
      if (Argument_File_Specified
          and then not Tool_Args.Transitive_Closure.Get)
        or else Tool_Args.Source_Files_Specified
      then
         Args.Append ("-u");

         for SF in First_SF_Id .. Last_Source loop
            Args.Append (Short_Source_Name (SF));
         end loop;
      else
         if Tool_Args.Transitive_Closure.Get then
            Args.Append ("-U");
         end if;

         if not Main_Unit.Is_Empty then
            for MU of Main_Unit loop
               Args.Append (String (MU));
            end loop;
         end if;
      end if;

      --  Append options specified through the "-cargs" section
      for Option of Tool_Args.Cargs_Section.Get loop
         Args.Append (To_String (Option));
      end loop;

      if Analyze_Compiler_Output then
         Args.Append ("-gnatec=" & Checker_Config_File.all);
         Args.Append ("-gnatcU");
         Args.Append ("-gnatwnA.d");

         if Use_gnatw_Option then
            Args.Append (Get_Warning_Option);
         end if;

         Args.Append ("-gnatyN");

         if Use_gnaty_Option then
            for S of Split (Get_Style_Option, ' ') loop
               Args.Append (S);
            end loop;
         end if;
      end if;

      --  Display the gprbuild call for debug purpose
      if Tool_Args.Debug_Mode.Get then
         Put (GPRbuild_Exec);
         for Arg of Args loop
            Put (" " & Arg);
         end loop;
         New_Line;
      end if;

      --  Spawn gprbuild and return the process handle
      Handle :=
        Spawn_Process (GPRbuild.all, Args, Output_File & ".out", Output_File);
      Free (GPRbuild);
      return Handle;
   end Spawn_GPRbuild;

   --------------------------
   -- Style_Rule_Parameter --
   --------------------------

   function Style_Rule_Parameter (Diag : String) return String is
      First_Idx        : Natural;
      String_To_Search : constant String :=
        (if Tool_Args.Show_Rule.Get then "style_checks:" else "[-gnaty");

   begin
      --  This function returns non-empty result only if .d parameter is
      --  specified for Warnings rule or if --show-rule option is set (that is
      --  if Diag ends with "[style_checks:<option>])"

      First_Idx := Index (Diag, String_To_Search);

      if First_Idx = 0 then
         return "";
      else
         First_Idx := First_Idx + String_To_Search'Length;
         return Diag (First_Idx .. First_Idx);
      end if;
   end Style_Rule_Parameter;

   ----------------------------
   -- Warning_Rule_Parameter --
   ----------------------------

   function Warning_Rule_Parameter (Diag : String) return String is
      First_Idx, Last_Idx : Natural;
      String_To_Search    : constant String :=
        (if Tool_Args.Show_Rule.Get then "warnings:" else "[-gnatw");

   begin
      --  This function returns non-empty result only if .d parameter is
      --  specified for Warnings rule or if --show-rule option is set (that is
      --  if Diag ends with "[warnings:<option>])"

      First_Idx := Index (Diag, String_To_Search);

      if First_Idx = 0 then
         return "";
      else
         First_Idx := First_Idx + String_To_Search'Length;
         Last_Idx :=
           (if Diag (First_Idx) in '.' | '_'
            then First_Idx + 1
            else First_Idx);
      end if;

      return Diag (First_Idx .. Last_Idx);
   end Warning_Rule_Parameter;

   -----------------------------------
   -- XML_Print_Active_Restrictions --
   -----------------------------------

   procedure XML_Print_Active_Restrictions (Indent_Level : Natural := 0) is
   begin
      XML_Report ("<rule id=""Restrictions"">", Indent_Level);

      for R in Restriction_Setting'Range loop

         if Restriction_Setting (R).Active then
            if R in All_Boolean_Restrictions then
               XML_Report
                 ("<parameter>" & To_Mixed (R'Img) & "</parameter>",
                  Indent_Level + 1);
            else
               for J in Restriction_Setting (R).Param.Iterate loop
                  XML_Report
                    ("<parameter>"
                     & To_Mixed (R'Img)
                     & "=>"
                     & Restriction_Setting (R).Param (J)
                     & "</parameter>",
                     Indent_Level + 1);
               end loop;
            end if;
         end if;
      end loop;

      for R in Special_Restriction_Setting'Range loop
         if Special_Restriction_Setting (R) then
            case R is
               when No_Dependence              =>
                  Forbidden_Units_Dictionary.Reset_Iterator;

                  while not Forbidden_Units_Dictionary.Done loop
                     XML_Report
                       ("<parameter>No_Dependence=>"
                        & Forbidden_Units_Dictionary.Next_Entry
                        & "</parameter>",
                        Indent_Level + 1);
                  end loop;

               when No_Use_Of_Entity           =>
                  Forbidden_Entities_Dictionary.Reset_Iterator;

                  while not Forbidden_Entities_Dictionary.Done loop
                     XML_Report
                       ("<parameter>No_Use_Of_Entity=>"
                        & Forbidden_Entities_Dictionary.Next_Entry
                        & "</parameter>",
                        Indent_Level + 1);
                  end loop;

               when No_Specification_Of_Aspect =>
                  Forbidden_Aspects_Dictionary.Reset_Iterator;

                  while not Forbidden_Aspects_Dictionary.Done loop
                     XML_Report
                       ("<parameter>No_Specification_Of_Aspect=>"
                        & Forbidden_Aspects_Dictionary.Next_Entry
                        & "</parameter>",
                        Indent_Level + 1);
                  end loop;
            end case;
         end if;
      end loop;

      XML_Report ("</rule>", Indent_Level);
   end XML_Print_Active_Restrictions;

   -----------------------------
   -- Append_XML_Restrictions --
   -----------------------------

   procedure Append_XML_Restrictions (Parent : DOM.Core.Node) is
      Rule : constant DOM.Core.Element := Add_Element (Parent, "rule");
   begin
      Set_Attribute (Rule, "id", "Restrictions");

      --  Boolean restrictions need only their name. For restrictions with
      --  parameters, emit one "name=>value" element per configured value.

      for R in Restriction_Setting'Range loop
         if Restriction_Setting (R).Active then
            if R in All_Boolean_Restrictions then
               Add_Element (Rule, "parameter", To_Mixed (R'Img));
            else
               for Param of Restriction_Setting (R).Param loop
                  Add_Element
                    (Rule, "parameter", To_Mixed (R'Img) & "=>" & Param);
               end loop;
            end if;
         end if;
      end loop;

      --  Restrictions outside System.Rident store their parameters in
      --  separate dictionaries. Emit one parameter element per forbidden
      --  unit, entity or aspect, using the corresponding restriction name.

      for R in Special_Restriction_Setting'Range loop
         if Special_Restriction_Setting (R) then
            case R is
               when No_Dependence              =>
                  Forbidden_Units_Dictionary.Reset_Iterator;

                  while not Forbidden_Units_Dictionary.Done loop
                     Add_Element
                       (Rule,
                        "parameter",
                        "No_Dependence=>"
                        & Forbidden_Units_Dictionary.Next_Entry);
                  end loop;

               when No_Use_Of_Entity           =>
                  Forbidden_Entities_Dictionary.Reset_Iterator;

                  while not Forbidden_Entities_Dictionary.Done loop
                     Add_Element
                       (Rule,
                        "parameter",
                        "No_Use_Of_Entity=>"
                        & Forbidden_Entities_Dictionary.Next_Entry);
                  end loop;

               when No_Specification_Of_Aspect =>
                  Forbidden_Aspects_Dictionary.Reset_Iterator;

                  while not Forbidden_Aspects_Dictionary.Done loop
                     Add_Element
                       (Rule,
                        "parameter",
                        "No_Specification_Of_Aspect=>"
                        & Forbidden_Aspects_Dictionary.Next_Entry);
                  end loop;
            end case;
         end if;
      end loop;
   end Append_XML_Restrictions;

end Lkql_Checker.Compiler;
