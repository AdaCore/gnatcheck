procedure Main is
begin
   --## rule off goto_statements ## This is my justification message
   goto x;  -- FLAG
   --## rule on goto_statements
   <<x>>
end Main;
