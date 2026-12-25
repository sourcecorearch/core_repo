#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# --- CONFIGURACIÓN GPG ---
GPG_KEY="92696E3480C588AA04FEF7DBD7BF0FF5DE135DDD"
# -------------------------

DB=core_repo.db.tar.gz
FILES=core_repo.files.tar.gz

STRICT=0
case "${1:-}" in
  "") ;;
  --strict) STRICT=1 ;;
  *) echo "Uso: $0 [--strict]" >&2; exit 2 ;;
esac

is_lfs_pointer() {
  head -c 200 -- "$1" 2>/dev/null | grep -aq '^version https://github.com'
}

shopt -s nullglob
packages=()
pointers=()
for pkg in *.pkg.tar.zst; do
  if is_lfs_pointer "$pkg"; then
    pointers+=("$pkg")
  else
    packages+=("$pkg")
  fi
done

if ((${#pointers[@]} > 0)); then
  if ((STRICT)); then
    echo "ERROR: paquetes LFS sin materializar:" >&2
    printf '  - %s\n' "${pointers[@]}" >&2
    echo "Ejecuta 'git lfs pull' o vuelve a lanzar sin --strict." >&2
    exit 1
  fi
  echo "⚠️  Paquetes LFS omitidos (sus entradas actuales se conservan):"
  printf '   - %s\n' "${pointers[@]}"
  echo "   Si cambió su versión, ejecuta 'git lfs pull' para indexarlos."
fi

if ((${#packages[@]} == 0)); then
  echo "ERROR: no hay paquetes reales para indexar." >&2
  exit 1
fi

echo "🔎 Validando paquetes..."
for pkg in "${packages[@]}"; do
  if ! bsdtar -xOf "$pkg" .PKGINFO >/dev/null 2>&1; then
    echo "ERROR: paquete inválido o corrupto: $pkg" >&2
    exit 1
  fi
done

echo "✍️  Verificando y generando firmas GPG de paquetes..."
for pkg in "${packages[@]}"; do
  if [[ ! -f "${pkg}.sig" ]]; then
    echo "   + Firmando: $pkg"
    gpg --detach-sign --use-agent --no-armor -u "$GPG_KEY" "$pkg"
  fi
done

tmpdir=$(mktemp -d "$PWD/.repo-tmp.XXXXXX")
trap 'rm -rf -- "$tmpdir"' EXIT

if [[ -f $DB ]]; then
  cp -- "$DB" "$tmpdir/$DB"
  [[ -f "${DB}.sig" ]] && cp -- "${DB}.sig" "$tmpdir/${DB}.sig"
fi
if [[ -f $FILES ]]; then
  cp -- "$FILES" "$tmpdir/$FILES"
  [[ -f "${FILES}.sig" ]] && cp -- "${FILES}.sig" "$tmpdir/${FILES}.sig"
fi

if [[ -f $tmpdir/$DB ]]; then
  mkdir -p "$tmpdir/prune"
  bsdtar -xf "$tmpdir/$DB" -C "$tmpdir/prune"
  for desc in "$tmpdir"/prune/*/desc; do
    [[ -f $desc ]] || continue
    filename=$(awk '/^%FILENAME%$/{getline; print; exit}' "$desc")
    [[ -n $filename ]] || continue
    if [[ ! -f $filename ]]; then
      pkgname=$(awk '/^%NAME%$/{getline; print; exit}' "$desc")
      echo "🧹 Quitando entrada obsoleta: $pkgname ($filename)"
      repo-remove -s -k "$GPG_KEY" "$tmpdir/$DB" "$pkgname"
      rm -f -- "${filename}.sig"
    fi
  done
fi

echo "📦 Running repo-add (con firma GPG)..."
repo-add -R -s -k "$GPG_KEY" "$tmpdir/$DB" "${packages[@]}"

[[ -s $tmpdir/$DB ]] || { echo "ERROR: la nueva DB está vacía." >&2; exit 1; }
[[ -s $tmpdir/$FILES ]] || { echo "ERROR: la nueva base de archivos está vacía." >&2; exit 1; }
[[ -s $tmpdir/${DB}.sig ]] || { echo "ERROR: falta la firma de la nueva DB." >&2; exit 1; }
bsdtar -tf "$tmpdir/$DB" >/dev/null

echo "🔁 Reemplazando base de datos y firmas..."
mv -f -- "$tmpdir/$DB" "$DB"
mv -f -- "$tmpdir/${DB}.sig" "${DB}.sig"
mv -f -- "$tmpdir/$FILES" "$FILES"
mv -f -- "$tmpdir/${FILES}.sig" "${FILES}.sig"

rm -f -- core_repo.db core_repo.db.sig core_repo.files core_repo.files.sig
cp -- "$DB" core_repo.db
cp -- "${DB}.sig" core_repo.db.sig
cp -- "$FILES" core_repo.files
cp -- "${FILES}.sig" core_repo.files.sig

echo "#####"
echo "Repo Update & Signed!!"
echo "#####"
