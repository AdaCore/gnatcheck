--
--  Copyright (C) 2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

with Ada.Streams.Stream_IO; use Ada.Streams.Stream_IO;

with Unicode.CES;
with Unicode.Encodings; use Unicode.Encodings;

with Lkql_Checker.Options; use Lkql_Checker.Options;
with Lkql_Checker.Output;  use Lkql_Checker.Output;

package body Lkql_Checker.XML is

   --------------
   -- Add_Text --
   --------------

   procedure Add_Text (Parent : Node; Value : String) is
      Text_Node : constant Node :=
        Append_Child
          (Parent, Create_Text_Node (Owner_Document (Parent), Value));
      pragma Unreferenced (Text_Node);
   begin
      null;
   end Add_Text;

   -----------------
   -- Add_Element --
   -----------------

   procedure Add_Element (Parent : Node; Name, Value : String) is
   begin
      Add_Text (Add_Element (Parent, Name), Value);
   end Add_Element;

   --------------------
   -- Write_And_Free --
   --------------------

   procedure Write_And_Free (Doc : in out Document; Output_File : String) is
      File     : File_Type;
      Encoding : Unicode_Encoding := Get_By_Name ("utf-8");
   begin
      --  Keep the UTF-8 encoding and XML declaration without emitting a BOM.
      Encoding.Encoding_Scheme.BOM := Unicode.CES.Unknown;
      Create (File, Out_File, Output_File);
      DOM.Core.Nodes.Write
        (Stream (File), Doc, Pretty_Print => True, Encoding => Encoding);
      Close (File);
      Free (Doc);
   exception
      when Name_Error | Use_Error | Device_Error =>
         Free (Doc);
         if Is_Open (File) then
            Close (File);
         end if;
         Error ("cannot open the file: " & Output_File);
         raise Fatal_Error;
      when others =>
         Free (Doc);
         if Is_Open (File) then
            Close (File);
         end if;
         raise;
   end Write_And_Free;

end Lkql_Checker.XML;
