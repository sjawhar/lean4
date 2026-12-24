/-
Copyright (c) 2019 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Init.Notation
public import Init.Data.Option.Coe

public section

namespace Lean

/-! # Private name support.

   Suppose the user marks as declaration `n` as private. Then, we create
   the name: `_private.<module_name>.0 ++ n`.
   We say `_private.<module_name>.0` is the "private prefix"

   We assume that `n` is a valid user name and does not contain
   `Name.num` constructors. Thus, we can easily convert from
   private internal name to the user given name.
-/

def privateHeader : Name := `_private

def mkPrivateNameCore (mainModule : Name) (n : Name) : Name :=
  Name.mkNum (privateHeader ++ mainModule) 0 ++ n

def isPrivateName : Name → Bool
  | n@(.str p _) => n == privateHeader || isPrivateName p
  | .num p _     => isPrivateName p
  | _            => false

/--
Return `true` if `n` is of the form `_private.<module_name>.0`
See comment above.
-/
def isPrivatePrefix (n : Name) : Bool :=
  match n with
  | .num p 0 => go p
  | _ => false
where
  go (n : Name) : Bool :=
    n == privateHeader ||
    match n with
    | .str p _ => go p
    | _ => false

private def privateToUserNameAux (n : Name) : Name :=
  match n with
  | .str p s => .str (privateToUserNameAux p) s
  | .num p i => if isPrivatePrefix n then .anonymous else .num (privateToUserNameAux p) i
  | _        => .anonymous

def privateToUserName? (n : Name) : Option Name :=
  if isPrivateName n then privateToUserNameAux n
  else none

def privateToUserName (n : Name) : Name :=
  if isPrivateName n then privateToUserNameAux n
  else n

private def privatePrefixAux : Name → Name
  | .str p _ => privatePrefixAux p
  | n        => n

def privatePrefix? (n : Name) : Option Name :=
  if isPrivateName n then privatePrefixAux n
  else none

private def privateKeysAux (n : Name) (acc : Array Name) : Array Name :=
  match n with
  | .str p s => privateKeysAux p (acc.push (.str p s))
  | .num p i => privateKeysAux p (acc.push (.num p i))
  | .anonymous => acc

/--
The names under a module's private prefix that decide whether a resolution of the private name `n` takes that module's
(`Lean.Environment.privateDeclarers`): `n` and each prefix of `n` that is not anonymous, longest first. Lean makes a
module's private name of `n`, or reserves it, only from a declaration under one of them: `n`'s own, or one under a
prefix of `n` that makes `n`'s a reserved name (`Lean.isReservedName`, such as `foo.congr_simp` from `foo`).
-/
def privateKeys (n : Name) : Array Name :=
  privateKeysAux n (Array.emptyWithCapacity 4)

end Lean
