package body Main is
   procedure P_Rec (R : in out Rec) is
   begin
      R := (B => True);  -- NOFLAG
   end P_Rec;


   procedure P_T1 (T : in out T1; T_Out : out T1) is
      Local_T : T1;
   begin
      T := (B => True);          -- FLAG
      T := ((B => True));        -- FLAG
      T := (((((B => True)))));  -- FLAG
      T_Out := (B => True);      -- NOFLAG
      Local_T := (B => True);    -- NOFLAG
   end P_T1;

   procedure P_Sub_T1 (ST : in out Sub_T1) is
   begin
      ST := (B => True);  -- FLAG
   end P_Sub_T1;

   procedure P_Der_T1 (DT : in out Der_T1) is
   begin
      DT := (B => True, I => 1);  -- FLAG
   end P_Der_T1;
end Main;
