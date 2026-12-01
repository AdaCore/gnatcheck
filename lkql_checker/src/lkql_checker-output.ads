--
--  Copyright (C) 2005-2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

--  This package contains various output routines.

with Ada.Exceptions; use Ada.Exceptions;
with Ada.Text_IO;    use Ada.Text_IO;

package Lkql_Checker.Output is

   Error_From_Warning : Boolean;
   --  Whether a warning message has been emitted while "warnings as errors"
   --  mode is enabled. This ensure the return code of the tool is not 0.

   procedure Print_Version_Info;
   --  Prints into Stderr the tool version information in the following format:
   --
   --  <tool> <version> (<date>)
   --  Copyright (C) 2004-<current year>, AdaCore.

   procedure Report_Unhandled_Exception (Ex : Exception_Occurrence);
   --  Reports an unhandled exception into Standard_Error

   procedure Report_Missing_File (From_File, Missing_File : String);
   --  Reports that a required file could not be found

   procedure Error (Message : String; Location : String := "");
   --  Sends ``Message`` into stderr, prefixed by "tool_name: error: " if
   --  ``Location`` is an empty string, otherwise the message is prefixed
   --  by "<location>: error: ".

   procedure Warning (Message : String; Location : String := "");
   --  Sends ``Message`` into stderr, prefixed by "tool_name: warning: ".

   procedure Hint (Message : String; Location : String := "");
   --  Sends ``Message`` into stderr as a hint for a previous diagnostic.

   procedure Info (Message : String; Location : String := "");
   --  Sends ``Message`` into stderr, prefixed by "tool_name: info: ".

   procedure Info_In_Tty (Message : String);
   --  Same as ``Info`` but send the message only if Stderr is a TTY. Also,
   --  ``Message`` is not added to the current ``Log_File``.

   procedure Print (Message : String; New_Line, Log_Message : Boolean := True);
   --  Send the given message to ``Standard_Error``, eventually adding a
   --  newline following the ``New_Line`` parameter.
   --  If ``Log_Message`` is ``True``, add the message to the ``Log_File``.

   procedure Print_In_Tty (Message : String; New_Line : Boolean := True);
   --  Same as the ``Print`` procedure, but send the message only if Stderr is
   --  a TTY. The message isn't isn't added to the ``Log_File``.

   Indent_String : constant String := "   ";
   --  Used as indentation element in various output

   ---------------------------
   -- Tool message emission --
   ---------------------------

   type Message_Tags is (Info, Hint, Warning, Error, None);
   --  Possible tags when displaying a message to the user

   procedure Emit_Message
     (Message     : String;
      Tag         : Message_Tags := None;
      Tool_Name   : Boolean := False;
      Location    : String := "";
      New_Line    : Boolean := False;
      Log_Message : Boolean := False);
   --  Common procedure to emit a message to the user in ``Standard_Error``,
   --  controlling the format of the message.
   --
   --  ``Tag``: Tag to add to the message when emitting it
   --  ``Tool_Name``: Whether to include the tool name at the start of the
   --                 message (ex: "gnatcheck: ...")
   --  ``Location`` : Location string to append to the message just before the
   --                 tag
   --  ``New_Line``: Whether to add a end-of-line character at the end of the
   --                message
   --  ``Log_Message``: Whether to log this message in the current ``Log_File``
   --                   if the ``-log`` argument has been provided

   ----------------------
   -- Tool report file --
   ----------------------

   procedure Open_Or_Create
     (File_Path : String; Mode : File_Mode; File : in out File_Type);
   --  Open the specified ``File_Path`` if it already exists, otherwise create
   --  it.
   --  This function handles possible exceptions with the manipulated file.

   procedure Set_Report_File;
   --  Create or open the text report, overwriting existing contents.
   --  Call only when text reporting is enabled.

   procedure Close_Report_File;
   --  Close the text report if it is open.

   --  The following routines should be called only after the call to
   --  ``Set_Report_File``. They should not be called after the call to
   --  ``Close_Report_File``.

   procedure Report (Message : String; Indent_Level : Natural := 0);
   --  Send ``Message`` into the text report and append a newline. Prefix it
   --  with ``Indent_Level`` copies of ``Indent_String``.

   procedure Report_No_EOL (Message : String; Indent_Level : Natural := 0);
   --  Similar to the previous routine, but it does not close the output line.

   procedure Report_EOL;
   --  Append a newline to the text report.

   -------------------
   -- Tool log file --
   -------------------

   --  The log file is the file to copy all the information sent into Stderr.

   procedure Open_Log_File;
   --  Creates and/or opens the tool log file. If the file with the same name
   --  as the name of the log file already exists, it is silently and
   --  unconditionally overridden.
   --  Note, that this procedure is supposed to be called *before* the tool
   --  creates the temporary directory and gets into it.
   --
   --  At the moment there is no possibility to specify the name for the log
   --  file, the name used for it is always tool_name.log.

   procedure Close_Log_File;
   --  Closes the report file (and stops copying the messages into it)

   function Get_Log_File_Path return String;
   --  Get the normalized path to the GNATcheck log file.

   procedure Print_Usage;
   --  Print the tool help, in the format generated by other GNAT tools for
   --  the '--help' option. Output is sent to Stdout.

end Lkql_Checker.Output;
