procedure Expressions (A : Integer) is
begin
   if A in 1 .. 3 or A + 1 in 1 .. 3 then  --  NOFLAG
      null;
   end if;
end Expressions;
