--
--  Copyright (C) 2026, AdaCore
--  SPDX-License-Identifier: GPL-3.0-or-later
--

with DOM.Core;           use DOM.Core;
with DOM.Core.Documents; use DOM.Core.Documents;
with DOM.Core.Nodes;     use DOM.Core.Nodes;

package Lkql_Checker.XML is

   procedure Add_Text (Parent : Node; Value : String);
   --  Append ``Value`` as a text node, without interpreting it as markup.

   function Add_Element (Parent : Node; Name : String) return Element
   is (Append_Child (Parent, Create_Element (Owner_Document (Parent), Name)));
   --  Create an element in ``Parent``'s document and append it to ``Parent``.

   procedure Add_Element (Parent : Node; Name, Value : String);
   --  Append an element containing ``Value`` as text.

   procedure Write_And_Free (Doc : in out Document; Output_File : String);
   --  Serialize ``Doc`` as formatted UTF-8 XML and write the result in the
   --  provided ``Output_File``. After the writing operation, release ``Doc``.

end Lkql_Checker.XML;
