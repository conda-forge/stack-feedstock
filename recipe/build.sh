#!/usr/bin/env bash
set -euxo pipefail

export CABAL_DIR="$SRC_DIR/.cabal"

# ghc osx-arm64 may ship unlit linked to a stale ghc-9.2.8 libiconv_compat path;
# no-op on ghc builds without the stale path (the awk match guards the rewrite)
if [[ "$(uname)" == "Darwin" ]]; then
  for u in "$BUILD_PREFIX"/lib/ghc-*/lib/bin/unlit "$BUILD_PREFIX"/lib/ghc-*/bin/unlit-ghc-*; do
    [[ -f "$u" ]] || continue
    old=$(otool -L "$u" | awk '/ghc-9\.2\.8\/lib\/libiconv_compat\.dylib/{print $1}')
    if [[ -n "$old" ]]; then
      ghc_dir=$(basename "$(dirname "$(dirname "$u")")")
      [[ "$ghc_dir" == ghc-* ]] || ghc_dir=$(basename "$(dirname "$(dirname "$(dirname "$u")")")")
      install_name_tool -change "$old" "@rpath/$ghc_dir/lib/libiconv_compat.dylib" "$u"
      codesign -f -s - "$u" || true
    fi
  done
fi

if [[ "${target_platform:-}" == win-* ]]; then
  # rattler-build sets USERPROFILE to the work dir; getAppUserDataDirectory fails unless these exist
  mkdir -p "$USERPROFILE/AppData/Roaming" "$USERPROFILE/AppData/Local"
  export APPDATA="$USERPROFILE/AppData/Roaming"
  export LOCALAPPDATA="$USERPROFILE/AppData/Local"
fi

cabal update hackage.haskell.org,2026-12-18T00:00:00Z

cd "$SRC_DIR"

# upstream's cabal.config freeze pins boot packages to the versions of upstream's ghc 9.10.3;
# conda's ghc ships different patch versions, so drop the pin (-any) for every global-db package; Cabal still comes from Hackage
# perl, not sed: BSD sed rejects the bracket expression
GLOBAL_PKGS="$(ghc-pkg list --global --simple-output --names-only | tr -d '\r')" \
  perl -i -pe 'BEGIN { @pk = split " ", $ENV{GLOBAL_PKGS} } for $p (@pk) { s/^([[:space:]]*,?[[:space:]]*(any\.)?)\Q$p\E ==[^,]*/$1$p -any/ }' cabal.config
echo "cabal.config packages relaxed to -any: $(grep -c ' -any' cabal.config)"
grep -E ' -any' cabal.config | head || true

extra_ghc_opts=()
inst_dir="$PREFIX/bin"
inc_dir="$PREFIX/include"
lib_dir="$PREFIX/lib"
if [[ "${target_platform:-}" == win-* ]]; then
  # tag tarball symlinks may be dangling on win; replace them with an empty file
  while IFS= read -r l; do
    rm -f "$l"
    : > "$l"
  done < <(find . -xtype l -not -path "./.cabal/*" 2>/dev/null)
  # upstream doc/*.md may be symlinks to root files (missing on win); cabal's sdist check
  # needs every literal extra-source-files entry to exist, so materialize them
  while IFS= read -r f; do
    [[ -n "$f" && "$f" != *[\*\?\[]* ]] || continue
    if [[ -L "$f" || ! -s "$f" ]]; then
      rm -f "$f"
      mkdir -p "$(dirname "$f")"
      b="$(basename "$f")"
      if [[ -s "$b" ]]; then
        cp "$b" "$f"
        echo "win: materialized $f from $b"
      else
        : > "$f"
        echo "win: materialized $f from empty"
      fi
    fi
  done < <(awk '
    { sub(/\r$/, "") }
    tolower($0) ~ /^[[:space:]]*extra-source-files[[:space:]]*:/ {
      inf = 1; sub(/^[^:]*:/, "")
    }
    inf && $0 ~ /^[^[:space:]]/ { inf = 0 }
    inf && $0 ~ /^[[:space:]]*[A-Za-z-]+[[:space:]]*:/ { inf = 0 }
    inf && $0 !~ /^[[:space:]]*--/ {
      gsub(/[,"]/, " ")
      n = split($0, a, /[[:space:]]+/)
      for (i = 1; i <= n; i++) if (a[i] != "") print a[i]
    }
  ' stack.cabal 2>/dev/null || true)
  inst_dir="$LIBRARY_BIN"
  inc_dir="$LIBRARY_INC"
  lib_dir="$LIBRARY_LIB"
  # ghc's windres wrapper mangles the manifest path; deps and build-tools need the flag too.
  # stack ships its own cabal.project, so only append to cabal.project.local
  printf 'package *\n  ghc-options: -fno-embed-manifest\n' >> cabal.project.local
  # autoconf eval under msys eats backslashes in native paths
  for v in CC CXX CPP LD AR NM RANLIB; do
    if [[ -n "${!v:-}" && "${!v}" != *" "* ]]; then
      export "$v=$(cygpath -m "${!v}")"
    fi
  done
  # cabal hands ghc's backslash gcc path to configure, whose msys eval eats the backslashes
  win_gcc="$(cygpath -m "$(command -v x86_64-w64-mingw32-gcc)")"
  extra_ghc_opts+=(--with-gcc="$win_gcc")
else
  extra_ghc_opts+=(--ghc-options="-optl-Wl,-rpath,$PREFIX/lib")
fi

# no splitmix constraint here: the freeze in cabal.config pins it, and the glibc 2.28 sysroot has getentropy
# --with-compiler=ghc overrides the upstream cabal.project "with-compiler: ghc-9.10.3"
# -f disable-git-info: the release tarball has no .git directory
cabal_args=(
  --with-compiler=ghc
  -f disable-git-info
  --installdir="$inst_dir"
  --install-method=copy
  --overwrite-policy=always
  --enable-executable-stripping
  --extra-include-dirs="$inc_dir"
  --extra-lib-dirs="$lib_dir"
  "${extra_ghc_opts[@]}"
)
if ! cabal install exe:stack --jobs="${CPU_COUNT:-2}" "${cabal_args[@]}"; then
  if [[ "${target_platform:-}" != win-* ]]; then
    exit 1
  fi
  echo "parallel cabal install failed; retrying serially with -v2"
  cabal install exe:stack --jobs=1 -v2 "${cabal_args[@]}"
fi

bash "$RECIPE_DIR/collect_licenses.sh"
