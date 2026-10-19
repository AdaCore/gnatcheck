--
--  Copyright (C) 2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

with Ada.Streams.Stream_IO; use Ada.Streams.Stream_IO;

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

   -----------
   -- Write --
   -----------

   procedure Write (Doc : Document; Output_File : String) is
      File : File_Type;
   begin
      Create (File, Out_File, Output_File);
      DOM.Core.Nodes.Write (Stream (File), Doc, Pretty_Print => True);
      Close (File);
   exception
      when others =>
         if Is_Open (File) then
            Close (File);
         end if;
         raise;
   end Write;

end Lkql_Checker.XML;
