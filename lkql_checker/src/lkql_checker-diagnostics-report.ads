--
--  Copyright (C) 2005-2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

--  This package provides report generation for GNATcheck.

with Ada.Calendar; use Ada.Calendar;
with Ada.Containers.Vectors;

with SARIF.Types;

package Lkql_Checker.Diagnostics.Report is

   type Statistics is private;
   --  Source statistics shared by report generators.

   type Aggregated_Project_Result is record
      Project_File : Unbounded_String;
      Report_File  : Unbounded_String;
      Exit_Code    : Integer;
   end record;
   --  Report location and exit status of one aggregated project.

   package Aggregated_Project_Result_Vectors is new
     Ada.Containers.Vectors
       (Index_Type   => Positive,
        Element_Type => Aggregated_Project_Result);

   function Prepare_Reports
     (Collector : in out Diagnostic_Collector) return Statistics;
   --  Process postponed exemptions and compute diagnostics and source
   --  statistics. Call once after collecting diagnostics, before generating
   --  reports or emitting console diagnostics.

   procedure Create_Auxiliary_Report_Files (Stats : Statistics);
   --  Create the shared rule and source lists using prepared ``Stats``.
   --  Do nothing for short reports.

   procedure Generate_Qualification_Report
     (Collector : in out Diagnostic_Collector; Stats : Statistics);
   --  Generate the qualification text report from ``Collector`` and prepared
   --  ``Stats``, respecting ``Lkql_Checker.Options.Short_Report``.

   procedure Generate_XML_Report
     (Collector   : in out Diagnostic_Collector;
      Stats       : Statistics;
      Output_File : String);
   --  Build a DOM report from ``Collector`` and prepared ``Stats``, then
   --  serialize it as formatted XML to ``Output_File``.

   procedure Generate_Aggregate_XML_Report
     (Child_Results : Aggregated_Project_Result_Vectors.Vector;
      Output_File   : String);
   --  Generate an XML report in ``Output_File`` for an aggregate project,
   --  referencing all reports from child projects provided through
   --  ``Child_Results``.

   procedure Print_Out_Diagnostics (Collector : in out Diagnostic_Collector);
   --  Print non-exempted diagnostics to stderr, respecting the diagnostic
   --  limit specified by the -m option (0 means unlimited).

   procedure Generate_SARIF_Report
     (Collector   : in out Diagnostic_Collector;
      Output_File : String;
      Start_Time  : Time;
      End_Time    : Time;
      Exit_Code   : Integer);
   --  Generate a SARIF 2.1.0 report from the diagnostics stored in
   --  ``Collector`` and write it to ``Output_File``. Rule violations are
   --  emitted as SARIF results; compiler and internal errors are emitted as
   --  tool execution notifications.

   procedure Write_SARIF_Root (Root : SARIF.Types.Root; Output_File : String);
   --  Serialize ``Root`` as a JSON string and write it to ``Output_File``.

   procedure Print_Report_Header;
   --  Generate the header with date, version, command line and runtime.

   procedure Process_User_Filename (Fname : String);
   --  Checks if Fname is the name of the existing file. If it is,
   --  sets it as the value of Lkql_Checker.Options.User_Info_File,
   --  otherwise generates warning and leaves User_Info_File unchanged.
   --  If User_Info_File is already set, and Fname denotes some
   --  existing file, generates a warning (user-defined part of the
   --  report file can be specified only once!) and leaves
   --  User_Info_File unchanged.

private

   type Statistics is record
      Checked_Sources                  : Natural := 0;
      Unverified_Sources               : Natural := 0;
      Fully_Compliant_Sources          : Natural := 0;
      Sources_With_Violations          : Natural := 0;
      Sources_With_Exempted_Violations : Natural := 0;
      Ignored_Sources                  : Natural := 0;
   end record;

end Lkql_Checker.Diagnostics.Report;
