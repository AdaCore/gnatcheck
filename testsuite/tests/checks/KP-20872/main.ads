package Main is
   type Rec is record
      B : Boolean;
   end record;
   procedure P_Rec (R : in out Rec);

   type T1 is tagged record
      B : Boolean;
   end record;
   procedure P_T1 (T : in out T1; T_Out : out T1);

   subtype Sub_T1 is T1;
   procedure P_Sub_T1 (ST : in out Sub_T1);

   type Der_T1 is new T1 with record
      I : Integer;
   end record;
   procedure P_Der_T1 (DT : in out Der_T1);
end Main;
