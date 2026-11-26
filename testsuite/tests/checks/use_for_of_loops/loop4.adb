procedure Loop4 is
   type Parent is array (Positive range <>) of Integer;
   subtype Subparent is Parent (1 .. 3);
   type Derived is new Subparent;

   X, Y : Derived := (others => 0);
begin
   for I in X'Range loop  --  NOFLAG
      X (I) := Y (I);
   end loop;
end Loop4;
