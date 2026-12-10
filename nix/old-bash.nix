# Plain GNU Bash of an old release, built only so the tests can run the
# recorders under the oldest Bash the specification supports (and under one
# it does not). These shells are test fixtures: they carry none of the
# distribution patches, including the 2014 "Shellshock" fixes, and must never
# be put on the dev shell's PATH or used to run anything else.
#
# Old Bash sources predate C99/C23 defaults and today's stricter GCC
# diagnostics, so they are compiled as gnu89 with the warnings that recent
# compilers promote to errors turned back into warnings. `format` hardening
# is disabled because these releases pass non-literal format strings.
# Only tested on Linux (x86_64); the dev shell does not build them on Darwin.
#
# `patchHashes` lists the hashes of upstream's official patches to apply,
# in order from the first (`bash43-001`, ...), for a release whose `.0` has
# a bug that every distributed build of it carries the fix for; the
# release is then built at that patch level (`4.3.2` for two patches).
# See: https://ftp.gnu.org/gnu/bash/
{
  lib,
  stdenv,
  fetchurl,
  version,
  hash,
  patchHashes ? [ ],
}:
let
  # `4.3` -> `43`, as the patch files are named.
  short = lib.replaceStrings [ "." ] [ "" ] version;
  patchLevel = builtins.length patchHashes;
in
stdenv.mkDerivation (
  {
    pname = "bash";
    version = if patchLevel == 0 then version else "${version}.${toString patchLevel}";
    src = fetchurl {
      url = "mirror://gnu/bash/bash-${version}.tar.gz";
      inherit hash;
    };
    configureFlags = [
      "--without-bash-malloc"
      "--disable-nls"
    ];
    env.NIX_CFLAGS_COMPILE = toString [
      "-std=gnu89"
      "-Wno-implicit-function-declaration"
      "-Wno-implicit-int"
      "-Wno-incompatible-pointer-types"
      "-Wno-int-conversion"
    ];
    # The old Makefiles are not reliably parallel-safe.
    enableParallelBuilding = false;
    hardeningDisable = [ "format" ];
    doCheck = false;
  }
  # Only with patches, so that a release built without any keeps its store
  # path.
  // lib.optionalAttrs (patchLevel > 0) {
    patches = lib.imap1 (
      n: patchHash:
      fetchurl {
        url = "mirror://gnu/bash/bash-${version}-patches/bash${short}-${lib.fixedWidthNumber 3 n}";
        hash = patchHash;
      }
    ) patchHashes;
    # Upstream's patches are made relative to the source directory.
    patchFlags = [ "-p0" ];
  }
)
