#!/usr/bin/env bash
# Kreator instalacji Home Assistant OS jako maszyny wirtualnej na TrueNAS SCALE / Community Edition.
# Bez opcji -k lub -y tylko sprawdza system i podpowiada, jak uruchomić kreator.
# Kreator niczego nie tworzy przed wybraniem "Instaluj".
#
# 1. Sprawdzenie systemu:     sudo bash haos-truenas-install.sh
# 2. Kreator instalacji:      sudo bash haos-truenas-install.sh -k
# Bez pytań:                  sudo bash haos-truenas-install.sh -p tank/vm -i br0 -y
#
# Opcje (podane z góry pomijają odpowiednie pytanie kreatora):
#   -p ZBIÓR    pula lub zbiór danych, w którym powstanie dysk VM (np. tank albo tank/vm)
#   -n NAZWA    nazwa VM i jej dysku (domyślnie: haos; tylko litery, cyfry i _)
#   -i NIC      karta sieciowa lub mostek do podłączenia VM (np. br0, enp3s0)
#   -c RDZENIE  liczba rdzeni (domyślnie: 2)
#   -m MiB      pamięć w MiB (domyślnie: 2048)
#   -s GiB      rozmiar dysku w GiB (domyślnie: 32, minimum 32)
#   -S          dysk Sparse: zajmuje tyle, ile zapisano, bez rezerwacji miejsca
#   -v WERSJA   wersja HAOS, także beta (domyślnie: najnowsza stabilna)
#   -a          włącz autostart VM przy starcie TrueNAS
#   -N          nie uruchamiaj VM po utworzeniu
#   -k          uruchom kreator instalacji
#   -y          instaluj bez pytań (wymaga -p oraz -i)
#   -h          pomoc

set -euo pipefail

PARENT="" NAME="" NIC="" CORES="" MEM="" SIZE_GIB="" VERSION="" AUTOSTART=""
START=true ASSUME_YES=false CHECK_ONLY=true FORCE_SPARSE=false SPARSE=false
ARGS=("$@")
REPO="home-assistant/operating-system"
MIB=$((1024 * 1024))
GIB=$((1024 * MIB))
MIN_POOL=$((8 * GIB))   # tyle musi być wolne w puli, żeby HAOS w ogóle ruszył

die()  { echo "BŁĄD: $*" >&2; exit 1; }
info() { echo ">>> $*"; }
warn() { echo "UWAGA: $*" >&2; }
size() { numfmt --to=iec-i --suffix=B "$1"; }
# Zwykły dysk rezerwuje całe miejsce od razu; TrueNAS pozwala zająć nim do 80% wolnego miejsca.
disk_needs() { echo $((${SIZE_GIB:-32} * GIB / 4 * 5)); }

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts "p:n:i:c:m:s:Sv:aNkyh" opt; do
  case "$opt" in
    p) PARENT="$OPTARG" ;;
    n) NAME="$OPTARG" ;;
    i) NIC="$OPTARG" ;;
    c) CORES="$OPTARG" ;;
    m) MEM="$OPTARG" ;;
    s) SIZE_GIB="$OPTARG" ;;
    S) FORCE_SPARSE=true ;;
    v) VERSION="$OPTARG" ;;
    a) AUTOSTART=true ;;
    N) START=false ;;
    k) CHECK_ONLY=false ;;
    y) ASSUME_YES=true CHECK_ONLY=false ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

# --- Parametry z wiersza poleceń ---------------------------------------------
is_int() { [[ "$1" =~ ^[1-9][0-9]{0,6}$ ]]; }
for value in "$CORES" "$MEM" "$SIZE_GIB"; do
  [ -z "$value" ] || is_int "$value" || die "rdzenie, pamięć i rozmiar muszą być liczbami całkowitymi większymi od zera"
done
[ -z "$SIZE_GIB" ] || [ "$SIZE_GIB" -ge 32 ] || die "obraz HAOS wymaga dysku co najmniej 32 GiB"
[[ "$NAME" =~ ^[A-Za-z0-9_]*$ ]] || die "nazwa VM może zawierać tylko litery, cyfry i _"
[[ "$VERSION" =~ ^[0-9A-Za-z.]*$ ]] || die "nieprawidłowa wersja HAOS: $VERSION"
if ! $CHECK_ONLY; then
  if $ASSUME_YES; then
    [[ -n "$PARENT" && -n "$NIC" ]] || die "opcja -y wymaga podania -p oraz -i (zobacz -h)"
  else
    [ -t 0 ] || die "kreator wymaga terminala: zapisz skrypt do pliku i uruchom go poleceniem sudo bash PLIK"
  fi
fi

# --- Krok 1: sprawdzenie systemu ---------------------------------------------
ERRORS=0 WARNINGS=0
c_ok()   { echo "      [ OK ]  $*"; }
c_warn() { echo "      [UWAGA] $*"; WARNINGS=$((WARNINGS + 1)); }
c_err()  { echo "      [BŁĄD]  $*"; ERRORS=$((ERRORS + 1)); }

in_list() { local x="$1" y; shift; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }

TN_VERSION="" TN_NUM=0 HOST_CPUS=1 MEM_FREE=0
DS_NAMES=() DS_FREE=() VM_NAMES=() NICS=() NIC_DESC=() NIC_BEST=0
REL_VERSION=() REL_DATE=() REL_BETA=() REL_URL=() REL_SIZE=() REL_SHA=() REL_STABLE=0
URL="" IMG_SIZE=0 SHA256="" BETA=false TMP_BASE="${TMPDIR:-/tmp}"

check_base() {
  local cmd missing=()
  if [ "$(id -u)" -eq 0 ]; then c_ok "Uprawnienia administratora"
  else c_err "Brak uprawnień administratora – uruchom: sudo bash $0"; return; fi

  for cmd in midclt jq curl xz qemu-img zfs sha256sum numfmt nproc; do
    command -v "$cmd" >/dev/null || missing+=("$cmd")
  done
  if [ "${#missing[@]}" -eq 0 ]; then c_ok "Potrzebne programy"
  else c_err "Brak programów: ${missing[*]} (czy to na pewno TrueNAS SCALE?)"; return; fi

  if ! TN_VERSION=$(midclt call system.version | tr -d '"'); then
    c_err "TrueNAS nie odpowiada na polecenia (midclt)"; return
  fi
  if [[ "$TN_VERSION" =~ ([0-9]+)\.([0-9]+) ]]; then
    TN_NUM=$((10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]}))   # np. 25.04 -> 2504
    case "$TN_NUM" in
      2404|2410|2504|2510|26*) c_ok "Wersja: $TN_VERSION" ;;
      *) c_warn "Wersja $TN_VERSION nie była sprawdzana z tym skryptem" ;;
    esac
  else
    c_err "Nie rozpoznaję wersji TrueNAS: $TN_VERSION"
  fi
}

check_hardware() {
  local answer
  if [ ! -e /dev/kvm ]; then
    c_err "Wirtualizacja niedostępna – włącz VT-x/AMD-V w BIOS-ie (a gdy TrueNAS sam jest maszyną wirtualną: wirtualizację zagnieżdżoną)"
  elif answer=$(midclt call vm.supports_virtualization) && [ "${answer,,}" = true ]; then
    c_ok "Wirtualizacja (KVM)"
  else
    c_err "TrueNAS zgłasza, że ten komputer nie obsługuje maszyn wirtualnych"
  fi

  HOST_CPUS=$(nproc)
  if [ -n "$CORES" ] && [ "$CORES" -gt "$HOST_CPUS" ]; then
    c_err "Podano $CORES rdzeni, a procesor ma wątków: $HOST_CPUS"
  else
    c_ok "Procesor, wątki: $HOST_CPUS"
  fi

  if ! MEM_FREE=$(midclt call vm.get_available_memory false); then
    MEM_FREE=0; c_warn "Nie udało się odczytać wolnej pamięci"
  elif [ "$MEM_FREE" -lt $((${MEM:-2048} * MIB)) ]; then
    c_warn "Wolna pamięć dla VM: $(size "$MEM_FREE"), potrzeba ${MEM:-2048} MiB – VM może się nie uruchomić"
  else
    c_ok "Wolna pamięć dla VM: $(size "$MEM_FREE")"
  fi
}

check_storage() {
  local list name free key most=0
  if ! list=$(zfs list -Hp -t filesystem -o name,avail,keystatus); then
    c_err "Nie udało się odczytać listy pul"; return
  fi
  while IFS=$'\t' read -r name free key; do
    case "$name" in
      ""|boot-pool|boot-pool/*|freenas-boot|freenas-boot/*|*/.system*|*/ix-apps*|*/ix-applications*|*/.ix-*) continue ;;
    esac
    [ "$key" != unavailable ] || continue   # zablokowany zbiór szyfrowany
    [ "$free" -ge "$MIN_POOL" ] || continue
    DS_NAMES+=("$name"); DS_FREE+=("$free")
    if [ -z "$PARENT" ] || [ "$name" = "$PARENT" ]; then
      if [ "$free" -gt "$most" ]; then most=$free; fi
    fi
  done <<<"$list"

  if [ "${#DS_NAMES[@]}" -eq 0 ]; then
    c_err "Brak puli z co najmniej $(size "$MIN_POOL") wolnego miejsca"
  elif [ -n "$PARENT" ] && ! in_list "$PARENT" "${DS_NAMES[@]}"; then
    c_err "Zbiór '$PARENT' nie istnieje, jest zablokowany, systemowy albo ma mniej niż $(size "$MIN_POOL") wolnego"
  elif ! $FORCE_SPARSE && [ "$most" -lt "$(disk_needs)" ]; then
    c_warn "Miejsce na dysk VM: $(size "$most"), a dysk ${SIZE_GIB:-32} GiB potrzebuje $(size "$(disk_needs)") – możliwy tylko dysk Sparse"
  else
    c_ok "Miejsce na dysk VM, pasujące zbiory danych: ${#DS_NAMES[@]}"
  fi

  if ! list=$(midclt call vm.query | jq -r '.[].name'); then
    c_err "Nie udało się odczytać listy maszyn wirtualnych"; return
  fi
  mapfile -t VM_NAMES <<<"$list"
  if [ -n "$NAME" ]; then
    if in_list "$NAME" "${VM_NAMES[@]}"; then c_err "Maszyna wirtualna '$NAME' już istnieje"; fi
    if [ -n "$PARENT" ] && zfs list -H "$PARENT/$NAME" >/dev/null 2>&1; then c_err "'$PARENT/$NAME' już istnieje"; fi
  fi
}

check_network() {
  local choices query nic line id type link ip used desc score best=-1
  # Do 25.10: {"br0": "br0", ...}; od 26: {"BRIDGE": [...], "MACVLAN": [...]}.
  if ! choices=$(midclt call vm.device.nic_attach_choices \
      | jq -r 'if (.BRIDGE | type) == "array" then (.BRIDGE[], .MACVLAN[]) else keys[] end'); then
    c_err "Nie udało się odczytać listy kart sieciowych"; return
  fi
  query=$(midclt call interface.query) || query='[]'
  # Karty należące do mostka lub agregacji są zajęte – VM trzeba podłączyć do nich pośrednio.
  used=$(jq -r '.[] | (.bridge_members // [])[], (.lag_ports // [])[]' <<<"$query") || used=""
  query=$(jq -r '.[] | [.id, (.type // ""), (.state.link_state // ""),
    ([.state.aliases[]? | select(.type == "INET") | .address] | first // "")] | join("|")' <<<"$query") || query=""

  while read -r nic; do
    [ -n "$nic" ] || continue
    ! grep -Fqx -- "$nic" <<<"$used" || continue
    desc="" score=0
    while IFS='|' read -r id type link ip; do
      [ "$id" = "$nic" ] || continue
      case "$link" in
        LINK_STATE_UP)   desc="połączona"; score=$((score + 4)) ;;
        LINK_STATE_DOWN) desc="brak połączenia" ;;
      esac
      if [ -n "$ip" ]; then desc="${desc:+$desc, }$ip"; score=$((score + 1)); fi
    done <<<"$query"
    if [[ "$nic" == br* ]]; then desc="mostek${desc:+, $desc}"; score=$((score + 2)); fi
    if [ "$score" -gt "$best" ]; then best=$score; NIC_BEST=${#NICS[@]}; fi
    NICS+=("$nic"); NIC_DESC+=("$desc")
  done <<<"$choices"

  if [ "${#NICS[@]}" -eq 0 ]; then
    c_err "Nie znalazłem karty sieciowej dla VM"
  elif [ -n "$NIC" ] && ! in_list "$NIC" "${NICS[@]}"; then
    c_err "Karta '$NIC' jest niedostępna lub należy do mostka; do wyboru: ${NICS[*]}"
  elif [ "$best" -lt 4 ]; then
    c_warn "Żadna karta nie zgłasza połączenia z siecią: ${NICS[*]}"
  else
    c_ok "Karty sieciowe: ${NICS[*]}"
  fi
}

# Ustawia wersję HAOS o podanym numerze na liście REL_*.
use_release() {
  VERSION="${REL_VERSION[$1]}" URL="${REL_URL[$1]}" IMG_SIZE="${REL_SIZE[$1]}" SHA256="${REL_SHA[$1]}" BETA="${REL_BETA[$1]}"
}

check_image() {
  local api="https://api.github.com/repos/$REPO/releases" releases list free
  local version date beta url size sha stable=0
  if [ -z "$VERSION" ]; then
    releases=$(curl -fsSL --connect-timeout 15 "$api?per_page=30") \
      || { c_err "Brak dostępu do GitHuba – sprawdź internet i DNS w TrueNAS"; return; }
  else
    releases=$(curl -fsSL --connect-timeout 15 "$api/tags/$VERSION" | jq '[.]') \
      || { c_err "Nie udało się pobrać danych HAOS $VERSION (brak internetu albo takiej wersji)"; return; }
  fi
  list=$(jq -r '.[] | select(.draft == false) | . as $rel | .assets[]
    | select(.name | test("^haos_ova-[0-9A-Za-z.]+\\.qcow2\\.xz$"))
    | [ (.name | ltrimstr("haos_ova-") | rtrimstr(".qcow2.xz")),
        ($rel.published_at // "" | .[0:10]),
        ($rel.prerelease | tostring),
        .browser_download_url,
        (.size | tostring),
        (.digest // "" | if startswith("sha256:") then ltrimstr("sha256:") else "" end)
      ] | join("|")' <<<"$releases") || list=""

  # Na listę trafia najnowsza beta (tylko nowsza od stabilnej) i cztery ostatnie wersje stabilne.
  while IFS='|' read -r version date beta url size sha; do
    [ -n "$version" ] || continue
    if [ "$beta" = true ]; then
      [ "${#REL_VERSION[@]}" -eq 0 ] || continue
    else
      [ "$stable" -lt 4 ] || break
      if [ "$stable" -eq 0 ]; then REL_STABLE=${#REL_VERSION[@]}; fi
      stable=$((stable + 1))
    fi
    REL_VERSION+=("$version"); REL_DATE+=("$date"); REL_BETA+=("$beta")
    REL_URL+=("$url"); REL_SIZE+=("$size"); REL_SHA+=("$sha")
  done <<<"$list"
  # Bez -v musi istnieć wersja stabilna; z -v akceptujemy także betę.
  if [ "${#REL_VERSION[@]}" -eq 0 ] || { [ -z "$VERSION" ] && [ "$stable" -eq 0 ]; }; then
    c_err "Nie znalazłem obrazu HAOS dla wersji: ${VERSION:-najnowsza stabilna}"; return
  fi
  use_release "$REL_STABLE"

  # Pobranie jednego bajtu: serwer z plikami to inny adres niż API GitHuba.
  if curl -fsSL --connect-timeout 15 -r 0-0 -o /dev/null "$URL"; then
    c_ok "Obraz Home Assistant OS $VERSION ($($BETA && echo "beta, ")$(size "$IMG_SIZE"))"
  else
    c_err "Obraz HAOS $VERSION jest niedostępny do pobrania"
  fi
  [ -n "$SHA256" ] || c_warn "GitHub nie podaje sumy SHA-256 tego obrazu – nie zostanie zweryfikowany"

  if [ ! -d "$TMP_BASE" ] || [ ! -w "$TMP_BASE" ]; then c_err "Nie można zapisywać w katalogu tymczasowym $TMP_BASE"; return; fi
  free=$(df -P -B1 "$TMP_BASE" | awk 'NR == 2 {print $4}')
  if [ "$free" -lt "$IMG_SIZE" ]; then
    c_err "Za mało miejsca w $TMP_BASE: $(size "$free"); wskaż inny katalog: sudo TMPDIR=/mnt/PULA/KATALOG bash $0"
  elif [ "$free" -lt $((IMG_SIZE * 4)) ]; then
    c_warn "W $TMP_BASE jest tylko $(size "$free") – może zabraknąć na rozpakowanie; inny katalog: sudo TMPDIR=/mnt/PULA/KATALOG bash $0"
  else
    c_ok "Miejsce na pliki tymczasowe: $(size "$free")"
  fi
}

echo
echo "=== Instalator Home Assistant OS na TrueNAS ==="
echo
echo "[1/8] Sprawdzam system"
check_base
if [ "$ERRORS" -eq 0 ]; then
  check_hardware
  check_storage
  check_network
  check_image
fi
echo
if [ "$ERRORS" -gt 0 ]; then
  echo "Wynik: błędy: $ERRORS, ostrzeżenia: $WARNINGS. Usuń błędy i uruchom skrypt ponownie – niczego nie zmieniono."
  exit 1
fi
echo "Wynik: błędy: 0, ostrzeżenia: $WARNINGS. Można instalować."
if $CHECK_ONLY; then
  # Podpowiedź zachowuje podane opcje i katalog tymczasowy.
  CMD="sudo"
  if [ -n "${TMPDIR:-}" ]; then CMD+=" TMPDIR=$(printf '%q' "$TMPDIR")"; fi
  CMD+=" bash $(printf '%q' "$0") -k"
  for value in "${ARGS[@]}"; do CMD+=" $(printf '%q' "$value")"; done
  echo
  echo "Niczego nie zainstalowano. Aby uruchomić kreator instalacji, wpisz:"
  echo
  echo "  $CMD"
  echo
  exit 0
fi

# --- Kreator -----------------------------------------------------------------
# menu DOMYŚLNA pozycja1 pozycja2 ... -> numer wybranej pozycji (od 0) w zmiennej MENU
MENU=0
menu() {
  local def="$1" i=1 item answer; shift
  for item in "$@"; do printf '      %d) %s\n' "$i" "$item"; i=$((i + 1)); done
  while true; do
    read -r -p "      Wybór [$def]: " answer || die "przerwano"
    answer="${answer:-$def}"
    if [[ "$answer" =~ ^[1-9][0-9]{0,3}$ ]] && [ "$answer" -le "$#" ]; then MENU=$((answer - 1)); return; fi
    echo "      Wpisz numer od 1 do $#."
  done
}

# ask_int PYTANIE DOMYŚLNA MIN MAX -> wynik w zmiennej NUMBER
NUMBER=0
ask_int() {
  local answer
  while true; do
    read -r -p "      $1 [$2]: " answer || die "przerwano"
    answer="${answer:-$2}"
    if is_int "$answer" && [ "$answer" -ge "$3" ] && [ "$answer" -le "$4" ]; then NUMBER=$answer; return; fi
    echo "      Wpisz liczbę od $3 do $4."
  done
}

ds_free() { local i; for i in "${!DS_NAMES[@]}"; do [ "${DS_NAMES[$i]}" != "$1" ] || echo "${DS_FREE[$i]}"; done; }
name_taken() { in_list "$1" "${VM_NAMES[@]}" || zfs list -H "$PARENT/$1" >/dev/null 2>&1; }
free_name() {
  local n="haos" i=2
  while name_taken "$n"; do n="haos$i"; i=$((i + 1)); done
  echo "$n"
}

step_version() {
  local i def=$REL_STABLE items=() text
  # Wersja podana przez -v: nie ma z czego wybierać.
  [ "${#REL_VERSION[@]}" -gt 1 ] || return 0
  for i in "${!REL_VERSION[@]}"; do
    text="${REL_VERSION[$i]}  (${REL_DATE[$i]}, "
    if [ "${REL_BETA[$i]}" = true ]; then text+="BETA – do eksperymentów)"; else text+="stabilna)"; fi
    if [ "$i" -eq "$REL_STABLE" ]; then text+="  <- zalecana"; fi
    items+=("$text")
    if [ "${REL_VERSION[$i]}" = "$VERSION" ]; then def=$i; fi
  done
  echo; echo "[2/8] Wersja systemu Home Assistant OS"
  menu $((def + 1)) "${items[@]}"
  use_release "$MENU"
}

step_storage() {
  local i def=0 items=()
  for i in "${!DS_NAMES[@]}"; do
    items+=("${DS_NAMES[$i]}  (wolne: $(size "${DS_FREE[$i]}"))")
    if [ -n "$PARENT" ]; then
      if [ "${DS_NAMES[$i]}" = "$PARENT" ]; then def=$i; fi
    elif [ "${DS_FREE[$i]}" -gt "${DS_FREE[$def]}" ]; then def=$i; fi
  done
  echo; echo "[3/8] Gdzie zainstalować?"
  menu $((def + 1)) "${items[@]}"
  PARENT="${DS_NAMES[$MENU]}"
}

step_network() {
  local i def=$NIC_BEST items=() text
  for i in "${!NICS[@]}"; do
    text="${NICS[$i]}${NIC_DESC[$i]:+  (${NIC_DESC[$i]})}"
    if [ "$i" -eq "$NIC_BEST" ]; then text+="  <- zalecana"; fi
    items+=("$text")
    if [ "${NICS[$i]}" = "$NIC" ]; then def=$i; fi
  done
  echo; echo "[4/8] Karta sieciowa"
  echo "      Mostek (br...) pozwala też Home Assistantowi łączyć się z samym TrueNAS."
  menu $((def + 1)) "${items[@]}"
  NIC="${NICS[$MENU]}"
}

step_resources() {
  local cores=2 def=1 rec1="" rec2=""
  if [ "$HOST_CPUS" -lt 2 ]; then cores=1; fi
  if [ "$MEM_FREE" -ge $((4096 * MIB)) ] && [ "$(ds_free "$PARENT")" -ge $((80 * GIB)) ]; then
    def=2 rec2="  <- zalecane"
  else
    rec1="  <- zalecane"
  fi
  echo; echo "[5/8] Zasoby (wolna pamięć: $(size "$MEM_FREE"), wolne miejsce: $(size "$(ds_free "$PARENT")"))"
  menu "$def" \
    "Podstawowe  rdzenie: $cores, 2 GiB RAM, dysk 32 GiB$rec1" \
    "Wygodne     rdzenie: $cores, 4 GiB RAM, dysk 64 GiB$rec2" \
    "Własne"
  case "$MENU" in
    0) CORES=$cores MEM=2048 SIZE_GIB=32 ;;
    1) CORES=$cores MEM=4096 SIZE_GIB=64 ;;
    2) ask_int "Liczba rdzeni" "${CORES:-$cores}" 1 "$HOST_CPUS"; CORES=$NUMBER
       ask_int "Pamięć w MiB" "${MEM:-2048}" 1024 1048576; MEM=$NUMBER
       ask_int "Dysk w GiB" "${SIZE_GIB:-32}" 32 65536; SIZE_GIB=$NUMBER ;;
  esac
}

step_name() {
  local def answer
  def="${NAME:-haos}"
  if name_taken "$def"; then def=$(free_name); fi
  echo; echo "[6/8] Nazwa maszyny (litery, cyfry i _)"
  while true; do
    read -r -p "      Nazwa [$def]: " answer || die "przerwano"
    answer="${answer:-$def}"
    if [[ ! "$answer" =~ ^[A-Za-z0-9_]+$ ]]; then echo "      Dozwolone są tylko litery (bez polskich znaków), cyfry i _."
    elif name_taken "$answer"; then echo "      Nazwa '$answer' jest już zajęta."
    else NAME="$answer"; return; fi
  done
}

step_autostart() {
  local answer
  echo; echo "[7/8] Uruchamiać Home Assistanta razem z TrueNAS?"
  while true; do
    read -r -p "      [T/n]: " answer || die "przerwano"
    case "${answer,,}" in
      ""|t|tak|y) AUTOSTART=true; return ;;
      n|nie)      AUTOSTART=false; return ;;
      *)          echo "      Wpisz t albo n." ;;
    esac
  done
}

yes_no() { if $1; then echo "tak"; else echo "nie"; fi; }

disk_fits() { [ "$(ds_free "$PARENT")" -ge "$(disk_needs)" ]; }

confirm_sparse() {
  local answer yellow="" reset=""
  if $FORCE_SPARSE || disk_fits; then return 0; fi
  if [ -t 1 ]; then yellow=$'\e[1;33m' reset=$'\e[0m'; fi
  cat <<EOF

$yellow      ============================================================
      UWAGA: za mało miejsca na zwykły dysk
      Wolne: $(size "$(ds_free "$PARENT")"), potrzeba: $(size "$(disk_needs)")

      Można utworzyć dysk Sparse, który rośnie razem z danymi.
      Gdy w puli skończy się miejsce, grozi to utratą danych.
      ============================================================$reset

EOF
  while true; do
    read -r -p "      Utworzyć dysk Sparse? [t/N]: " answer || die "przerwano"
    case "${answer,,}" in
      t|tak|y)  return 0 ;;
      ""|n|nie) return 1 ;;
      *)        echo "      Wpisz t albo n." ;;
    esac
  done
}

summary() {
  if $FORCE_SPARSE || ! disk_fits; then SPARSE=true; else SPARSE=false; fi
  cat <<EOF

[8/8] Podsumowanie
      TrueNAS:      $TN_VERSION
      HAOS:         $VERSION$($BETA && echo " (BETA)")
      Maszyna:      $NAME (rdzenie: $CORES, RAM: $MEM MiB)
      Dysk:         $PARENT/$NAME ($SIZE_GIB GiB$($SPARSE && echo ", Sparse"))
      Sieć:         $NIC
      Autostart:    $(yes_no "$AUTOSTART")
      Start teraz:  $(yes_no "$START")

EOF
  if $BETA; then warn "HAOS $VERSION to wersja testowa – może zawierać błędy, nie używaj jej do domu, który ma działać"; fi
  if [[ "$NIC" != br* ]]; then
    warn "'$NIC' nie jest mostkiem: HA i TrueNAS zwykle nie połączą się ze sobą przez tę kartę (np. udziały SMB/NFS)"
  fi
  if $START && [ "$MEM_FREE" -lt $((MEM * MIB)) ]; then
    warn "wolna pamięć to $(size "$MEM_FREE"), a VM potrzebuje $MEM MiB – może się nie uruchomić"
  fi
  if ! disk_fits; then
    warn "za mało miejsca w '$PARENT' na dysk $SIZE_GIB GiB (wolne $(size "$(ds_free "$PARENT")"), potrzeba $(size "$(disk_needs)"))"
    if $FORCE_SPARSE; then warn "gdy w puli skończy się miejsce, dysk Sparse grozi utratą danych"; fi
  fi
}

if $ASSUME_YES; then
  NAME="${NAME:-haos}" CORES="${CORES:-2}" MEM="${MEM:-2048}" SIZE_GIB="${SIZE_GIB:-32}" AUTOSTART="${AUTOSTART:-false}"
  if [ "$CORES" -gt "$HOST_CPUS" ]; then CORES=$HOST_CPUS; fi
  if name_taken "$NAME"; then die "nazwa '$NAME' jest już zajęta – podaj inną (-n)"; fi
  summary
  $FORCE_SPARSE || disk_fits || die "za mało miejsca na dysk; aby mimo to utworzyć dysk Sparse, dodaj -S"
else
  echo "Enter wybiera wartość w nawiasie [ ]. Ctrl+C przerywa. Nic nie powstanie przed wybraniem \"Instaluj\"."
  step_version
  [ -n "$PARENT" ] || step_storage
  [ -n "$NIC" ] || step_network
  if [[ -n "$CORES$MEM$SIZE_GIB" ]]; then
    CORES="${CORES:-2}" MEM="${MEM:-2048}" SIZE_GIB="${SIZE_GIB:-32}"
    if [ "$CORES" -gt "$HOST_CPUS" ]; then CORES=$HOST_CPUS; fi
  else
    step_resources
  fi
  if [ -z "$NAME" ] || name_taken "$NAME"; then step_name; fi
  [ -n "$AUTOSTART" ] || step_autostart
  while true; do
    summary
    menu 1 "Instaluj" "Zmień ustawienia" "Anuluj"
    case "$MENU" in
      0) if confirm_sparse; then break; fi ;;
      1) step_version; step_storage; step_network; step_resources; step_name; step_autostart ;;
      2) echo "Anulowano. Niczego nie zmieniono."; exit 0 ;;
    esac
  done
fi
echo

ZVOL="$PARENT/$NAME"
ZDEV="/dev/zvol/${ZVOL// /+}"   # w ścieżce urządzenia spacje są zamieniane na +

# --- Pobranie obrazu ---------------------------------------------------------
WORK=$(mktemp -d "$TMP_BASE/haos-install.XXXXXX")
ZVOL_CREATED=false VM_ID="" DONE=false
# Po błędzie lub przerwaniu usuwa tylko to, co utworzyło to uruchomienie skryptu.
cleanup() {
  set +e
  rm -rf "$WORK"
  $DONE && return
  echo "Instalacja nie została ukończona." >&2
  if [ -n "$VM_ID" ]; then
    echo "Usuwam VM '$NAME' (id $VM_ID)..." >&2
    if ! midclt call vm.delete "$VM_ID" >/dev/null; then
      warn "nie udało się usunąć VM '$NAME'; usuń ręcznie ją oraz zvol '$ZVOL'"
      return
    fi
  fi
  if $ZVOL_CREATED; then
    echo "Usuwam zvol '$ZVOL'..." >&2
    midclt call pool.dataset.delete "$ZVOL" >/dev/null \
      || warn "nie udało się usunąć zvola '$ZVOL'; usuń go ręcznie"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

info "Pobieram Home Assistant OS $VERSION"
curl -fL --progress-bar -o "$WORK/haos.qcow2.xz" "$URL" || die "pobieranie nie powiodło się"
if [ -n "$SHA256" ]; then
  info "Sprawdzam sumę SHA-256..."
  echo "$SHA256  $WORK/haos.qcow2.xz" | sha256sum -c --status - || die "suma SHA-256 pobranego obrazu się nie zgadza"
fi
UNPACKED=$(xz --robot --list "$WORK/haos.qcow2.xz" | awk '$1 == "totals" {print $5}')
TMP_FREE=$(df -P -B1 "$WORK" | awk 'NR == 2 {print $4}')
[ "$TMP_FREE" -ge "$UNPACKED" ] \
  || die "za mało miejsca na rozpakowanie w $TMP_BASE (wolne $(size "$TMP_FREE"), potrzeba $(size "$UNPACKED")); wskaż inny katalog: sudo TMPDIR=/mnt/PULA/KATALOG bash $0"
info "Rozpakowuję obraz..."
xz -d "$WORK/haos.qcow2.xz" || die "nie udało się rozpakować obrazu"

# --- Zvol --------------------------------------------------------------------
info "Tworzę dysk $ZVOL"
midclt call pool.dataset.create "$(jq -n --arg name "$ZVOL" --argjson size $((SIZE_GIB * GIB)) --argjson sparse "$SPARSE" \
  '{name: $name, type: "VOLUME", volsize: $size, sparse: $sparse, force_size: $sparse}')" >/dev/null \
  || die "nie udało się utworzyć dysku $ZVOL"
ZVOL_CREATED=true
for _ in $(seq 1 30); do [ -e "$ZDEV" ] && break; sleep 1; done
[ -e "$ZDEV" ] || die "urządzenie $ZDEV się nie pojawiło"

info "Wgrywam obraz na dysk..."
qemu-img convert -p -O raw "$WORK/haos.qcow2" "$ZDEV" || die "nie udało się wgrać obrazu"

# --- Maszyna wirtualna -------------------------------------------------------
info "Tworzę maszynę wirtualną $NAME"
VM_JSON=$(midclt call vm.create "$(jq -n --arg name "$NAME" --arg desc "Home Assistant OS $VERSION" \
  --argjson cores "$CORES" --argjson mem "$MEM" --argjson autostart "$AUTOSTART" \
  '{name: $name, description: $desc, vcpus: 1, cores: $cores, threads: 1, memory: $mem,
    bootloader: "UEFI", autostart: $autostart, time: "UTC", shutdown_timeout: 90}')") \
  || die "nie udało się utworzyć VM"
VM_ID=$(jq -r '.id' <<<"$VM_JSON")
[[ "$VM_ID" =~ ^[0-9]+$ ]] || { VM_ID=""; die "TrueNAS nie zwrócił numeru VM – sprawdź listę maszyn w GUI"; }

# Od TrueNAS 25.04 dtype jest w attributes; starsze wersje mają go na górnym poziomie.
add_device() {
  local dtype="$1" order="$2" attrs="$3" filter
  if [ "$TN_NUM" -ge 2504 ]; then
    filter='{vm: $vm, order: $order, attributes: ($attrs + {dtype: $dtype})}'
  else
    filter='{vm: $vm, order: $order, dtype: $dtype, attributes: $attrs}'
  fi
  midclt call vm.device.create "$(jq -n --argjson vm "$VM_ID" --argjson order "$order" --arg dtype "$dtype" \
      --argjson attrs "$attrs" "$filter")" >/dev/null \
    || die "nie udało się dodać urządzenia $dtype do VM"
}
add_device DISK 1001 "$(jq -n --arg path "$ZDEV" '{path: $path, type: "VIRTIO"}')"
# Stały MAC: bez niego TrueNAS może losować nowy adres, a HA dostawać inne IP z DHCP.
MAC=$(midclt call vm.random_mac | tr -d '"')
add_device NIC  1002 "$(jq -n --arg nic "$NIC" --arg mac "$MAC" '{type: "VIRTIO", nic_attach: $nic, mac: $mac}')"
DONE=true   # VM jest kompletna; błąd samego startu nie może jej usunąć

if $START; then
  info "Uruchamiam VM..."
  if ! midclt call vm.start "$VM_ID" >/dev/null; then
    START=false
    warn "VM została utworzona, ale się nie uruchomiła (powód powyżej)"
  fi
fi

echo
echo "Home Assistant OS $VERSION jest zainstalowany jako VM '$NAME' (id $VM_ID, MAC $MAC)."
manual_ip() {
  echo "Adres IP sprawdzisz w routerze (po adresie MAC $MAC) albo w GUI TrueNAS:"
  echo "  Maszyny wirtualne > $NAME > Serial Shell, login: root (bez hasła), polecenie: ha network info"
  echo "Potem otwórz w przeglądarce:  http://ADRES_IP:8123"
}
if ! $START; then
  echo "VM nie jest uruchomiona – włącz ją w GUI: Maszyny wirtualne > $NAME > Start."
  manual_ip
  exit 0
fi

# --- Adres IP i gotowość panelu ----------------------------------------------
WAIT_IP=300 WAIT_PANEL=900 WAIT_STEP=5
VIRSH=() DOMAIN="" HA_IP=""

# Szuka maszyny w libvirt po adresie MAC (nazwa domeny zależy od wersji TrueNAS).
find_domain() {
  local uri name names
  command -v virsh >/dev/null || return 1
  for uri in "qemu+unix:///system?socket=/run/truenas_libvirt/libvirt-sock" "qemu:///system"; do
    names=$(timeout 10 virsh -c "$uri" list --name 2>/dev/null) || continue
    while read -r name; do
      [ -n "$name" ] || continue
      if timeout 10 virsh -c "$uri" domiflist "$name" 2>/dev/null </dev/null | grep -Fi -- "$MAC" >/dev/null; then
        VIRSH=(timeout 10 virsh -c "$uri"); DOMAIN="$name"; return 0
      fi
    done <<<"$names"
  done
  return 1
}

# Ustawia HA_IP: pyta samą maszynę (agent QEMU w HAOS), a w razie braku odpowiedzi tablicę ARP.
find_ip() {
  local ip=""
  if [ -n "$DOMAIN" ] || find_domain; then
    ip=$("${VIRSH[@]}" domifaddr "$DOMAIN" --source agent --full 2>/dev/null \
      | awk -v mac="$MAC" 'tolower($2) == tolower(mac) && $3 == "ipv4" && !n++ {sub(/\/.*/, "", $4); print $4}') || ip=""
  fi
  if [ -z "$ip" ]; then
    ip=$(ip -4 neigh show 2>/dev/null \
      | awk -v mac="$MAC" 'index(tolower($0), tolower(mac)) && !/FAILED/ && !n++ {print $1}') || ip=""
  fi
  [ -n "$ip" ] || return 1
  HA_IP="$ip"
}

# Świeży HA, gotowy do założenia konta, zwraca tu listę kroków konfiguracji.
panel_ready() {
  local body
  body=$(curl -fsS --max-time 5 "http://$HA_IP:8123/api/onboarding" 2>/dev/null) || return 1
  [[ "$body" == *'"step"'* ]]
}

# wait_for SEKUNDY POLECENIE
wait_for() {
  local end=$((SECONDS + $1)); shift
  while true; do
    if "$@"; then echo; return 0; fi
    if [ "$SECONDS" -ge "$end" ]; then echo; return 1; fi
    printf '.'
    sleep "$WAIT_STEP"
  done
}

trap 'echo; echo "Przerwano czekanie. VM działa dalej.${HA_IP:+ Adres: http://$HA_IP:8123}"; exit 0' INT
echo
echo "Czekam, aż Home Assistant wstanie – zwykle kilka minut (Ctrl+C przerywa tylko czekanie)."
info "Ustalam adres IP maszyny"
if ! wait_for "$WAIT_IP" find_ip; then
  warn "nie udało się ustalić adresu IP – sprawdź, czy karta '$NIC' jest w sieci z serwerem DHCP"
  manual_ip
  exit 0
fi
c_ok "Adres IP: $HA_IP"

reachable() { ping -c 1 -W 2 "$HA_IP" >/dev/null 2>&1; }

# Bez mostka TrueNAS zwykle nie ma połączenia ze swoją VM – wtedy nie ma na co czekać.
PANEL=wait
if [[ "$NIC" != br* ]]; then
  info "Sprawdzam połączenie TrueNAS z maszyną"
  wait_for 20 reachable || PANEL=unreachable
fi
if [ "$PANEL" = wait ]; then
  info "Czekam na panel Home Assistanta"
  if wait_for "$WAIT_PANEL" panel_ready; then PANEL=ready; else PANEL=slow; fi
fi
case "$PANEL" in
  ready)       c_ok "Panel działa i czeka na założenie konta" ;;
  slow)        c_warn "Panel jeszcze nie odpowiada – pierwszy start może potrwać dłużej" ;;
  unreachable) echo "      [INFO]  Karta '$NIC' nie jest mostkiem, więc TrueNAS nie może sam sprawdzić panelu. To normalne." ;;
esac

echo
echo "=== Gotowe ==="
echo
echo "  Otwórz w przeglądarce:  http://$HA_IP:8123"
if [ "$PANEL" != ready ]; then
  echo "  Pierwszy start trwa kilka minut – jeśli strona się nie otwiera, odczekaj i odśwież."
  echo "  Strona diagnostyczna:   http://$HA_IP:4357"
fi
echo
echo "Załóż konto od razu – dopóki go nie ma, może to zrobić każdy w Twojej sieci."
echo "W routerze zarezerwuj adres $HA_IP dla MAC $MAC, żeby się nie zmieniał."
