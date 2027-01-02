#!/bin/bash
# Firma los paquetes en lote, actualiza la base de datos de core_repo y,
# tras confirmación del usuario, hace commit y push.
# Uso: ./update_repo.sh [--strict]
# Alternar cuentas: gh auth switch -u sourcecorearch / gh auth switch -u archlatam
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# --- CONFIGURACIÓN GPG ---
GPG_KEY="${GPG_KEY:-92696E3480C588AA04FEF7DBD7BF0FF5DE135DDD}"
# -------------------------
GH_ACCOUNT="${GH_ACCOUNT:-sourcecorearch}"

DB=core_repo.db.tar.gz
FILES=core_repo.files.tar.gz

STRICT=0
case "${1:-}" in
  "") ;;
  --strict) STRICT=1 ;;
  *) echo "Uso: $0 [--strict]" >&2; exit 2 ;;
esac

die() { echo "ERROR: $*" >&2; exit 1; }

switch_gh_account() {
  local want=$1 got
  gh auth switch -u "$want"
  got=$(gh api user --jq .login) || die "no se pudo validar la cuenta con 'gh api user'"
  [[ $got == "$want" ]] || die "cuenta GitHub activa '$got' != '$want'"
  echo "   Cuenta GitHub activa: $got"
}

commit_and_push() {
  local root msg_default=$1 msg answer
  root=$(git rev-parse --show-toplevel)
  cd -- "$root"
  git add -- x86_64
  if git diff --cached --quiet; then
    echo "   No hay cambios para commitear."
    return 0
  fi
  git diff --cached --stat
  read -r -p "Mensaje de commit [$msg_default]: " msg || true
  msg=${msg:-$msg_default}
  read -r -p "¿Crear commit y hacer push a origin/main? [s/N] " answer || true
  if [[ $answer != [sS] ]]; then
    echo "   Cancelado: cambios en el índice, sin commit ni push."
    return 0
  fi
  git -c user.name="Jose Dragic" -c user.email="corelinuxx@gmail.com" commit -m "$msg"
  switch_gh_account "$GH_ACCOUNT"
  git push origin main
}

is_lfs_pointer() {
  head -c 200 -- "$1" 2>/dev/null | grep -aq '^version https://git-lfs.github.com/spec/v1'
}

# ¿El paquete ya tiene una firma válida hecha con GPG_KEY?
has_valid_sig() {
  [[ -f $1.sig ]] || return 1
  gpg --status-fd 1 --verify "$1.sig" "$1" 2>/dev/null |
    awk -v k="$GPG_KEY" '$2 == "VALIDSIG" && ($3 == k || $NF == k) {ok=1} END {exit !ok}'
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
signed=0
for pkg in "${packages[@]}"; do
  if ! has_valid_sig "$pkg"; then
    echo "   + Firmando: $pkg"
    gpg --yes --local-user "$GPG_KEY" --output "$pkg.sig" --detach-sign "$pkg"
    signed=$((signed + 1))
  fi
done
echo "   Firmas nuevas: $signed de ${#packages[@]} paquetes."

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/core-repo.XXXXXX")
trap 'rm -rf -- "$tmpdir"' EXIT

# Partimos de la DB actual para conservar las entradas de paquetes LFS.
for f in "$DB" "$DB.sig" "$FILES" "$FILES.sig"; do
  if [[ -f $f ]]; then
    cp -- "$f" "$tmpdir/$f"
  fi
done

# Quitar entradas que apunten a archivos que ya no existen.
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
    fi
  done
fi

# pacman >= 6.1 solo guarda las firmas en la DB con --include-sigs
add_opts=(--include-sigs -s -k "$GPG_KEY")
if repo-add --help 2>&1 | grep -q -- '--include-sigs'; then
  add_opts+=(--include-sigs)
fi

echo "📦 Running repo-add (con firma GPG)..."
repo-add "${add_opts[@]}" "$tmpdir/$DB" "${packages[@]}"

# Verificación antes de publicar nada.
for f in "$DB" "$DB.sig" "$FILES" "$FILES.sig"; do
  [[ -s $tmpdir/$f ]] || { echo "ERROR: falta $f o está vacío." >&2; exit 1; }
done
bsdtar -tf "$tmpdir/$DB" >/dev/null

echo "🔁 Reemplazando base de datos y firmas..."
for f in "$DB" "$DB.sig" "$FILES" "$FILES.sig"; do
  mv -f -- "$tmpdir/$f" "$f"
done

rm -f -- core_repo.db core_repo.db.sig core_repo.files core_repo.files.sig
cp -- "$DB" core_repo.db
cp -- "$DB.sig" core_repo.db.sig
cp -- "$FILES" core_repo.files
cp -- "$FILES.sig" core_repo.files.sig

# Borrar firmas de paquetes que ya no están.
for sig in *.pkg.tar.zst.sig; do
  [[ -f ${sig%.sig} ]] || rm -f -- "$sig"
done

echo "#####"
echo "Repo Update & Signed!!"
echo "#####"

commit_and_push "Actualizar base de datos de core_repo"
