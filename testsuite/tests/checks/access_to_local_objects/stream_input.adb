with Ada.Streams;
with Ada.Streams.Stream_IO;

procedure Stream_Input is
   type Rec (D : access Integer := new Integer'(0)) is limited null record;

   File : Ada.Streams.Stream_IO.File_Type;
   S : Ada.Streams.Root_Stream_Type'Class
     renames Ada.Streams.Stream_IO.Stream (File).all;
   Value : Integer;
begin
   Value := Rec'Input (S'Access).D.all;  --  NOFLAG
end Stream_Input;
