#!/usr/bin/env bash
# Дополнительные имена сертификата Let's Encrypt (bcm/bin/lib/ssl_certs.sh, [ssl] alt_names):
# какие имена уходят в acme.sh, когда выпуск идёт принудительно, что происходит с
# конфигом домена при неудаче и ставит ли продление клиент на узле, где его нет.
# Без кластера, без сети и без root: acme.sh и socat — заглушки, сертификаты — самоподписанные.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
command -v openssl >/dev/null 2>&1 || { echo "SKIP: нет openssl"; exit 0; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/acme/deploy" "$T/certs" "$T/vendor"

# Заглушка acme.sh: записывает аргументы; на --issue — как настоящий — сначала
# пишет новый список имён в конфиг домена, потом возвращает код из файла rc.
cat > "$T/vendor/acme.sh" <<'STUB'
#!/usr/bin/env bash
T="$(cd "$(dirname "$0")/.." && pwd)"
printf '%s\n' "$*" >> "$T/calls"
case " $* " in
    *" --issue "*)
        [[ -d "$T/acme/main.example_ecc" ]] && echo "Le_Alt='changed-by-acme'" > "$T/acme/main.example_ecc/main.example.conf"
        exit "$(cat "$T/rc" 2>/dev/null || echo 0)" ;;
esac
exit 0
STUB
chmod +x "$T/vendor/acme.sh"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/socat"; chmod +x "$T/bin/socat"
PATH="$T/bin:$PATH"

export SSL_RENEW_ENV=/nonexistent LOG_FILE="$T/ssl.log"
export ACME_HOME="$T/acme" ACME_BIN="$T/vendor/acme.sh" CERT_DIR="$T/certs"
export DOMAIN="main.example" LE_EMAIL="ops@main.example" VIP="192.0.2.10" ACME_METHOD="http"
# shellcheck source=../bcm/bin/lib/ssl_certs.sh
source bcm/bin/lib/ssl_certs.sh 2>/dev/null

fails=0
check() {
    local what="$1" want="$2" got="$3"
    if [[ "$got" == "$want" ]]; then
        echo "  ✓ ${what}: ${got}"
    else
        echo "  ✗ ${what}: ждали «${want}», получили «${got}»"
        fails=$((fails + 1))
    fi
}
# Самоподписанный сертификат с заданными именами → файл «действующего» сертификата.
mkcert() {
    local san="" n
    for n in "$@"; do san+="${san:+,}DNS:${n}"; done
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
        -subj "/CN=$1" -addext "subjectAltName=${san}" \
        -keyout "$T/key.pem" -out "$T/acme/deploy/main.example.fullchain.pem" 2>/dev/null
}
issue_args() { grep -- '--issue' "$T/calls" 2>/dev/null | tail -1; }
names_of()   { issue_args | grep -oE -- '-d [^ ]+' | tr '\n' ' ' | sed 's/ $//'; }
forced()     { issue_args | grep -q -- '--force' && echo да || echo нет; }
run_issue()  { : > "$T/calls"; issue "${1:-}" 2>/dev/null; echo $?; }

ALT_NAMES=""
check "без дополнительных имён — одно имя" "main.example" "$(_wanted_names | tr '\n' ' ' | sed 's/ $//')"
ALT_NAMES="Support.Example, main.example  help.example,support.example"
check "список: запятые и пробелы, регистр, повторы" "main.example support.example help.example" \
    "$(_wanted_names | tr '\n' ' ' | sed 's/ $//')"

ALT_NAMES="support.example"
check "первый выпуск: код" 0 "$(run_issue)"
check "первый выпуск: имена в acme.sh" "-d main.example -d support.example" "$(names_of)"
check "первый выпуск: без --force" нет "$(forced)"

mkcert main.example
check "в сертификате нет нового имени: код" 0 "$(run_issue)"
check "в сертификате нет нового имени: --force" да "$(forced)"

mkcert main.example support.example
check "имена совпадают: код" 0 "$(run_issue)"
check "имена совпадают: без --force" нет "$(forced)"

ALT_NAMES=""
run_issue >/dev/null
check "имя убрали из списка: --force" да "$(forced)"
check "имя убрали из списка: имена в acme.sh" "-d main.example" "$(names_of)"

ALT_NAMES="support.example"
mkdir -p "$T/acme/main.example_ecc"
echo "Le_Alt='no'" > "$T/acme/main.example_ecc/main.example.conf"
mkcert main.example
echo 1 > "$T/rc"
check "выпуск не прошёл: код" 1 "$(run_issue)"
check "выпуск не прошёл: конфиг домена возвращён" "Le_Alt='no'" "$(cat "$T/acme/main.example_ecc/main.example.conf")"
echo 0 > "$T/rc"
run_issue >/dev/null
check "выпуск прошёл: конфиг домена — новый" "Le_Alt='changed-by-acme'" "$(cat "$T/acme/main.example_ecc/main.example.conf")"

ALT_NAMES="*.main.example"
check "wildcard при HTTP-01: отказ" 1 "$(run_issue)"
check "wildcard при HTTP-01: acme.sh не вызван" "" "$(issue_args)"
ALT_NAMES="support.example"

mkcert main.example support.example
cat "$T/acme/deploy/main.example.fullchain.pem" "$T/key.pem" > "$T/certs/main.example.pem"
check "статус показывает дополнительное имя" "(+ support.example)" "$(status | grep -o '(+ [^)]*)')"

# Разбор списка, введённого в меню 12 → 3 (функция берётся из файла меню как есть).
eval "$(sed -n '/^_ssl_alt_normalize() {/,/^}/p' bcm/menu/12_ssl.sh)"
norm() { local o; o=$(_ssl_alt_normalize "$1" "main.example"); echo "$?:${o}"; }
check "меню: список приводится к виду a,b" "0:support.example,help.example" "$(norm ' Support.example, help.example support.example,MAIN.example')"
check "меню: пустой список допустим" "0:" "$(norm '')"
check "меню: wildcard по форме допустим" "0:*.main.example" "$(norm '*.main.example')"
check "меню: имя без точки — отказ" "1:localhost" "$(norm 'support.example localhost')"
check "меню: посторонние символы — отказ" "1:a.example;rm" "$(norm 'a.example;rm')"
check "меню: адрес со схемой — отказ" "1:https://a.example" "$(norm 'https://a.example')"

# Клиент acme.sh уезжает на второй балансировщик вместе с dnsapi (ssh — заглушка,
# распаковывает поток в каталог «соседа»).
mkdir -p "$T/peer" "$T/vendor/dnsapi"; echo hook > "$T/vendor/dnsapi/dns_cf.sh"
ssh() { tar -C "$T/peer" -xf -; }
_sync_acme_bin 192.0.2.3 2>/dev/null
unset -f ssh
check "клиент передан на второй балансировщик" да "$([[ -x "$T/peer/acme.sh" ]] && echo да || echo нет)"
check "dnsapi передан вместе с клиентом" hook "$(cat "$T/peer/dnsapi/dns_cf.sh" 2>/dev/null)"

# Продление на узле без клиента: _holds_vip и загрузка — заглушки.
_holds_vip() { return 0; }
ENSURED=0
_ensure_acme() { ENSURED=$((ENSURED + 1)); cp "$T/acme.keep" "$ACME_BIN"; }
mv "$ACME_BIN" "$T/acme.keep"
renew >/dev/null 2>&1
check "продление, клиента нет, сертификаты есть — клиент ставится" 1 "$ENSURED"
rm -f "$ACME_BIN"; rm -rf "$T/acme/main.example_ecc"
renew >/dev/null 2>&1
check "продление, клиента нет, выпуска не было — пропуск" 1 "$ENSURED"

echo
if [[ $fails -eq 0 ]]; then echo "все проверки имён сертификата прошли"; else echo "провалено: ${fails}"; exit 1; fi
