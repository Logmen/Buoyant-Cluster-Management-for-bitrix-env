#!/usr/bin/env bash
# shellcheck disable=SC2034,SC1091,SC2155,SC2015,SC2181,SC2206
# =============================================================================
# ssl_certs.sh — централизованное управление SSL-сертификатами кластера (на LB).
#
# TLS терминируется ТОЛЬКО на HAProxy (LB): один pem на оба LB в /etc/haproxy/certs/,
# web-нодам публичный сертификат не нужен (бэкенды ходят по HTTP :80, Apache видит
# HTTPS=on через X-Forwarded-Proto). Запускается НА LB-ноде; с web-ноды вызывается
# по SSH из меню BCM (menu/12_ssl.sh).
#
# Действия:
#   --install-pem <file> [domain]  установить готовый pem (fullchain+key одним файлом)
#                                  локально: валидация → certs dir → reload haproxy
#   --issue [--force]              выпуск Let's Encrypt. Метод — ACME_METHOD в env:
#                                    http   — HTTP-01, acme.sh --standalone; challenge
#                                             маршрутизирует acme_backend HAProxy (нужен
#                                             публичный :80 на VIP)
#                                    dns_cf — DNS-01 через Cloudflare API (CF_Token с
#                                             правами Zone.DNS:Edit); публичный :80 не
#                                             нужен, поддерживает wildcard (*.домен)
#                                  Имена сертификата: DOMAIN и дополнительные из
#                                  ALT_NAMES (SAN, один сертификат на все имена).
#                                  Набор имён изменился — перевыпуск без --force.
#   --deploy                       reloadcmd acme.sh: собрать pem из выпущенного серта,
#                                  установить локально + разнести на peer-LB + синк
#                                  состояния acme (учётка/конфиг) и самого клиента
#                                  acme.sh на peer'ы
#   --renew [--force]              продление (systemd-timer на обоих LB): работает
#                                  только на держателе VIP — нет гонки двух выпусков
#   --status                       сертификаты в certs dir: subject/SAN/срок
#
# Параметры — из /etc/bitrix-cluster/ssl-renew.env (раскатывает install.sh / меню).
# Let's Encrypt невозможно проверить без публичного DNS/:80 — на закрытой лабе
# выпуск дойдёт до challenge и упадёт по таймауту валидации (это ожидаемо).
#
# НЕ ставить `set -e`: операции с peer'ами best-effort, а acme.sh использует
# exit 2 как штатный «продление не требуется».
# =============================================================================
set -uo pipefail

ENV_FILE="${SSL_RENEW_ENV:-/etc/bitrix-cluster/ssl-renew.env}"
# shellcheck source=/dev/null
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

SELF_NODE="${SELF_NODE:-$(hostname -s 2>/dev/null || echo '?')}"
SELF_IP="${SELF_IP:-}"
LB_PEERS="${LB_PEERS:-}"                  # пробел-разделённый список IP всех LB (включая себя)
WEB_PEERS="${WEB_PEERS:-}"                # IP web-нод: серт раздаётся и им — на ЛОКАЛЬНЫЙ
                                          # nginx :443. Клиентский TLS терминирует LB, но
                                          # self-check'и Bitrix (check_socket и др.) ходят на
                                          # ssl://домен:443 → 127.0.0.1 (hosts-фикс) → без
                                          # реального серта валидация падает (Socket error [0])
WEB_CERT="${WEB_CERT:-/etc/nginx/ssl/cert.pem}"   # bitrix-env: cert и key одним pem
DOMAIN="${DOMAIN:-}"
ALT_NAMES="${ALT_NAMES:-}"                # дополнительные имена ТОГО ЖЕ сертификата (SAN),
                                          # через пробел или запятую; [ssl] alt_names
PORTAL_DOMAIN="${PORTAL_DOMAIN:-}"          # домен портала: только его серт уходит на web-ноды
LE_EMAIL="${LE_EMAIL:-}"
VIP="${VIP:-}"
CERT_DIR="${CERT_DIR:-/etc/haproxy/certs}"
ACME_HOME="${ACME_HOME:-/etc/bitrix-cluster/acme}"
ACME_BIN="${ACME_BIN:-/opt/bcm/vendor/acme.sh}"
ACME_VERSION="${ACME_VERSION:-3.1.1}"     # тег acme.sh для автозагрузки (fallback master)
ACME_HTTP_PORT="${ACME_HTTP_PORT:-8402}"  # порт standalone-ответчика (= acme_backend HAProxy)
ACME_CA="${ACME_CA:-letsencrypt}"         # letsencrypt | letsencrypt_test (staging)
ACME_METHOD="${ACME_METHOD:-http}"        # http (standalone) | dns_cf (Cloudflare DNS-01)
CF_Token="${CF_Token:-}"                  # API-токен Cloudflare (Zone.DNS:Edit) для dns_cf;
                                          # после первого выпуска acme.sh сам хранит его в
                                          # account.conf (SAVED_CF_Token) — для продлений
SSH_KEY="${SSH_KEY:-/etc/bitrix-cluster/cluster_id_rsa}"
LOG_FILE="${LOG_FILE:-/var/log/bcm/ssl-renew.log}"
HAPROXY_CFG="${HAPROXY_CFG:-/etc/haproxy/haproxy.cfg}"

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=8
          -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o LogLevel=ERROR)

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [${SELF_NODE}] $*"
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
    echo "$msg" >&2
}

_other_peers() {
    local p
    for p in $LB_PEERS; do
        [[ "$p" == "$SELF_IP" ]] && continue
        echo "$p"
    done
}

_reachable() {
    timeout 8 ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "root@${1}" "exit 0" 2>/dev/null
}

# Держит ли этот узел VIP (= VRRP-master)
_holds_vip() {
    [[ -n "$VIP" ]] && ip -4 addr 2>/dev/null | grep -q "inet ${VIP}/"
}

# ──── Валидация pem (cert+chain+key одним файлом, формат HAProxy) ─────────────
# Проверяем: серт читается, ключ читается, публичные ключи совпадают, срок не вышел.
_validate_pem() {
    local pem="$1"
    [[ -s "$pem" ]] || { log "ОШИБКА: pem пуст или не найден: $pem"; return 1; }
    local cert_pub key_pub
    cert_pub=$(openssl x509 -in "$pem" -noout -pubkey 2>/dev/null) \
        || { log "ОШИБКА: в $pem не найден сертификат."; return 1; }
    key_pub=$(openssl pkey -in "$pem" -pubout 2>/dev/null) \
        || { log "ОШИБКА: в $pem не найден приватный ключ."; return 1; }
    if [[ "$cert_pub" != "$key_pub" ]]; then
        log "ОШИБКА: ключ в $pem не соответствует сертификату."
        return 1
    fi
    if ! openssl x509 -in "$pem" -noout -checkend 0 >/dev/null 2>&1; then
        log "ОШИБКА: сертификат в $pem уже истёк."
        return 1
    fi
    return 0
}

# ──── Проверить конфиг и бесшовно перечитать HAProxy ─────────────────────────
_reload_haproxy() {
    # ⚠️ Проверяем ТАК ЖЕ, как читает юнит: базовый файл ВМЕСТЕ с conf.d. Проверка
    # одного haproxy.cfg даёт ложную ошибку, если он ссылается на бэкенд из conf.d
    # (`unable to find required use_backend`) → reload отменялся бы на исправном
    # конфиге, и продление сертификата тихо не доезжало бы до HAProxy.
    if ! haproxy -c -f "$HAPROXY_CFG" -f /etc/haproxy/conf.d/ -q 2>>"$LOG_FILE"; then
        log "ОШИБКА: haproxy -c не прошёл — reload отменён."
        return 1
    fi
    systemctl reload haproxy 2>>"$LOG_FILE" \
        && log "haproxy перечитан (seamless reload)." \
        || { log "ОШИБКА: systemctl reload haproxy."; return 1; }
}

# ──── Установить pem локально ────────────────────────────────────────────────
# install_pem <pem-файл> [domain]; domain по умолчанию — CN сертификата.
install_pem() {
    local pem="$1"
    local domain="${2:-}"
    _validate_pem "$pem" || return 1

    if [[ -z "$domain" ]]; then
        domain=$(openssl x509 -in "$pem" -noout -subject -nameopt RFC2253 2>/dev/null \
                 | sed -n 's/.*CN=\([^,]*\).*/\1/p')
        [[ -z "$domain" ]] && domain="cluster"
    fi
    # wildcard (*.домен при DNS-01) в имени файла неудобен — заменяем
    domain="${domain/\*/wildcard}"

    mkdir -p "$CERT_DIR"
    install -m 600 "$pem" "${CERT_DIR}/${domain}.pem" \
        || { log "ОШИБКА: не удалось записать ${CERT_DIR}/${domain}.pem"; return 1; }
    # Заглушку убираем: HAProxy берёт default-серт из crt-каталога по алфавиту,
    # и localhost.pem иначе остался бы default'ом для клиентов без SNI.
    [[ "$domain" != "localhost" ]] && rm -f "${CERT_DIR}/localhost.pem"
    log "Сертификат установлен: ${CERT_DIR}/${domain}.pem ($(openssl x509 -in "$pem" -noout -enddate 2>/dev/null))"
    _reload_haproxy
}

# ──── acme.sh: убедиться, что клиент на месте (одиночный shell-скрипт) ────────
# Загрузка одного файла из репо acme.sh: тег ACME_VERSION → fallback master.
_fetch_acme_file() {
    local rel="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    if ! curl -fsSL "https://raw.githubusercontent.com/acmesh-official/acme.sh/${ACME_VERSION}/${rel}" \
            -o "$dst" 2>>"$LOG_FILE"; then
        log "Тег ${ACME_VERSION} недоступен для ${rel}, пробую master..."
        curl -fsSL "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/${rel}" \
            -o "$dst" 2>>"$LOG_FILE" \
            || { log "ОШИБКА: не удалось загрузить ${rel} (нет интернета на LB?)."; return 1; }
    fi
    return 0
}

_ensure_acme() {
    [[ -x "$ACME_BIN" ]] && return 0
    log "acme.sh не найден — загружаю (тег ${ACME_VERSION})..."
    _fetch_acme_file "acme.sh" "$ACME_BIN" || return 1
    chmod +x "$ACME_BIN"
    log "acme.sh загружен: $ACME_BIN"
}

# DNS-хук Cloudflare: acme.sh ищет dnsapi/ рядом с самим скриптом (_SCRIPT_HOME)
_ensure_dnsapi_cf() {
    local hook="$(dirname "$ACME_BIN")/dnsapi/dns_cf.sh"
    [[ -s "$hook" ]] && return 0
    log "Загружаю DNS-хук Cloudflare (dnsapi/dns_cf.sh)..."
    _fetch_acme_file "dnsapi/dns_cf.sh" "$hook" || return 1
    chmod +x "$hook"
}

_acme() {
    "$ACME_BIN" --home "$ACME_HOME" "$@"
}

# ──── Имена сертификата ───────────────────────────────────────────────────────
# Нужные имена: DOMAIN первым, затем ALT_NAMES — по одному в строке, в нижнем
# регистре, без повторов. read -ra, а не `for n in $X`: имя вида *.домен в
# неквотированном списке раскрылось бы как шаблон файлов.
_wanted_names() {
    local -a raw=()
    local n seen=" "
    read -ra raw <<< "${DOMAIN} ${ALT_NAMES//,/ }"
    for n in "${raw[@]}"; do
        n="${n,,}"
        [[ "$seen" == *" ${n} "* ]] && continue
        seen+="${n} "
        printf '%s\n' "$n"
    done
}

# DNS-имена из SAN сертификата — по одному в строке, в нижнем регистре.
_pem_names() {
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*DNS:\([^ ]*\).*/\1/p' | tr '[:upper:]' '[:lower:]'
}

# Совпадает ли набор имён сертификата с нужным (порядок не важен).
_names_match() {
    [[ "$(_pem_names "$1" | sort -u)" == "$(_wanted_names | sort -u)" ]]
}

# Конфиг домена в состоянии acme.sh (ECC-каталог у 3.x, без суффикса — у RSA).
_domain_conf() {
    local d
    for d in "${ACME_HOME}/${DOMAIN}_ecc" "${ACME_HOME}/${DOMAIN}"; do
        [[ -f "${d}/${DOMAIN}.conf" ]] && { echo "${d}/${DOMAIN}.conf"; return 0; }
    done
    return 1
}

# ──── Выпуск Let's Encrypt (HTTP-01 standalone или DNS-01 Cloudflare) ─────────
issue() {
    local force="${1:-}"
    [[ -z "$DOMAIN" ]]   && { log "ОШИБКА: DOMAIN не задан в ${ENV_FILE}."; return 1; }
    [[ -z "$LE_EMAIL" ]] && { log "ОШИБКА: LE_EMAIL не задан в ${ENV_FILE}."; return 1; }
    _ensure_acme || return 1
    mkdir -p "$ACME_HOME"

    local -a names=()
    mapfile -t names < <(_wanted_names)
    local n names_str="${names[*]}"
    local args=(--issue)
    for n in "${names[@]}"; do
        if [[ "$n" == \** && "$ACME_METHOD" != "dns_cf" ]]; then
            log "ОШИБКА: имя ${n} — wildcard, а он выпускается только через DNS-01 (Cloudflare)."
            return 1
        fi
        args+=(-d "$n")
    done
    args+=(--server "$ACME_CA" --accountemail "$LE_EMAIL" --log "$LOG_FILE")

    # Набор имён изменился (добавили/убрали имя в [ssl] alt_names) — перевыпускаем,
    # не дожидаясь срока: иначе действующий сертификат считался бы «ещё годным».
    local cur="${ACME_HOME}/deploy/${DOMAIN}.fullchain.pem"
    if [[ "$force" != "--force" && -s "$cur" ]] && ! _names_match "$cur"; then
        log "Набор имён изменился: в сертификате [$(_pem_names "$cur" | sort -u | tr '\n' ' ' | sed 's/ $//')], нужно [${names_str}] — перевыпуск."
        force="--force"
    fi

    # ⚠️ acme.sh записывает новый список имён в конфиг домена ДО проверки. Если выпуск
    # не пройдёт (DNS нового имени не смотрит на VIP), продление по таймеру пошло бы
    # уже с этим списком и падало до истечения сертификата. Поэтому конфиг домена
    # сохраняем и при неудаче возвращаем: действующий сертификат продлевается как раньше.
    local dconf="" dconf_prev=""
    if dconf=$(_domain_conf); then
        dconf_prev=$(mktemp /tmp/bcm-acme-conf.XXXXXX)
        cp -p "$dconf" "$dconf_prev"
    fi

    if [[ "$ACME_METHOD" == "dns_cf" ]]; then
        _ensure_dnsapi_cf || { rm -f "$dconf_prev"; return 1; }
        # Токен обязателен при первом выпуске; при повторных acme.sh берёт
        # SAVED_CF_Token из account.conf (синкается на peer'ы вместе с ACME_HOME).
        if [[ -z "$CF_Token" ]] && ! grep -q '^SAVED_CF_Token=' "${ACME_HOME}/account.conf" 2>/dev/null; then
            log "ОШИБКА: CF_Token не задан в ${ENV_FILE} и не сохранён в account.conf."
            log "Нужен API-токен Cloudflare с правами Zone.DNS:Edit на зону домена (меню 12 → 3)."
            rm -f "$dconf_prev"
            return 1
        fi
        [[ -n "$CF_Token" ]] && export CF_Token
        args+=(--dns dns_cf)
        log "Выпуск сертификата на имена [${names_str}] (CA: ${ACME_CA}, DNS-01 Cloudflare)..."
    else
        if ! command -v socat >/dev/null 2>&1; then
            log "ОШИБКА: socat не установлен (нужен acme.sh --standalone): dnf install -y socat"
            rm -f "$dconf_prev"
            return 1
        fi
        args+=(--standalone --httpport "$ACME_HTTP_PORT")
        log "Выпуск сертификата на имена [${names_str}] (CA: ${ACME_CA}, HTTP-01 standalone :${ACME_HTTP_PORT})..."
    fi
    [[ "$force" == "--force" ]] && args+=(--force)
    _acme "${args[@]}"
    local rc=$?
    if [[ $rc -eq 2 ]]; then
        log "Сертификат ещё действителен — выпуск пропущен acme.sh (это не ошибка)."
    elif [[ $rc -ne 0 ]]; then
        log "ОШИБКА: acme.sh --issue завершился с кодом ${rc} (см. ${LOG_FILE})."
        if [[ "$ACME_METHOD" == "dns_cf" ]]; then
            log "Частые причины: токен без прав Zone.DNS:Edit на зону; зона не в Cloudflare."
        else
            log "Частые причины: DNS одного из имён [${names_str}] не указывает на VIP ${VIP:-?}; :80 закрыт снаружи."
        fi
        if [[ -n "$dconf_prev" ]]; then
            cp -p "$dconf_prev" "$dconf" \
                && log "Конфиг домена в acme возвращён к прежнему: действующий сертификат продлевается с прежним набором имён."
            rm -f "$dconf_prev"
        fi
        return 1
    fi
    rm -f "$dconf_prev"

    # install-cert фиксирует пути + reloadcmd; acme.sh сам вызовет reloadcmd (--deploy)
    # сейчас и при каждом будущем продлении через --cron.
    # ⚠️ acme.sh НЕ создаёт каталоги под --*-file (touch падает) — создаём сами.
    mkdir -p "${ACME_HOME}/deploy"
    _acme --install-cert -d "$DOMAIN" \
        --fullchain-file "${ACME_HOME}/deploy/${DOMAIN}.fullchain.pem" \
        --key-file       "${ACME_HOME}/deploy/${DOMAIN}.key.pem" \
        --reloadcmd      "/opt/bcm/bin/lib/ssl_certs.sh --deploy" \
        || { log "ОШИБКА: acme.sh --install-cert."; return 1; }
    # Отдельный pem дополнительного имени (ставили раньше через меню 12 → 2) теперь
    # лишний: у HAProxy на одно имя оказалось бы два сертификата.
    for n in "${names[@]:1}"; do
        [[ -f "${CERT_DIR}/${n/\*/wildcard}.pem" ]] \
            && log "ВНИМАНИЕ: в ${CERT_DIR} остался отдельный ${n/\*/wildcard}.pem — HAProxy может отдавать его вместо общего сертификата. Уберите файл на всех LB и перечитайте HAProxy."
    done
    log "Выпуск завершён: [${names_str}]."
}

# ──── Серт на web-ноды (локальный nginx :443 для self-check'ов Bitrix) ───────
# bitrix-env держит в /etc/nginx/ssl/cert.pem серт и ключ ОДНИМ файлом — наш pem
# подходит как есть. Откат при провале nginx -t.
# Покрывает ли pem имя хоста (CN/SAN, wildcard — один уровень).
_pem_covers() {
    local pem="$1" host="$2" n names
    [[ -n "$host" ]] || return 1
    names=$( { openssl x509 -in "$pem" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS:\([^ ]*\).*/\1/p';
               openssl x509 -in "$pem" -noout -subject -nameopt RFC2253 2>/dev/null | sed -n 's/.*CN=\([^,]*\).*/\1/p'; } )
    for n in $names; do
        [[ "$n" == "$host" ]] && return 0
        if [[ "$n" == \*.* ]]; then
            local suffix="${n#\*}"
            [[ "$host" == *"$suffix" && "${host%"$suffix"}" != *.* && -n "${host%"$suffix"}" ]] && return 0
        fi
    done
    return 1
}

_deploy_to_webs() {
    local pem="$1" ip
    # ⚠️ На web-ноды уходит ТОЛЬКО серт домена портала: nginx там держит один cert.pem,
    # и всё, что на web ходит в https://<портал> (домен смотрит в 127.0.0.1: self-check'и
    # Битрикса, MCP-коннектор), проверяет имя. Серт дополнительного домена (support.*)
    # заменил бы его и ломал эти вызовы «hostname does not match» (ловили вживую).
    if [[ -n "$PORTAL_DOMAIN" ]] && ! _pem_covers "$pem" "$PORTAL_DOMAIN"; then
        log "серт не покрывает домен портала ${PORTAL_DOMAIN} — на web-ноды не раздаётся (только LB, по SNI)."
        return 0
    fi
    for ip in $WEB_PEERS; do
        if ! _reachable "$ip"; then
            log "web ${ip} недоступен — серт для локального :443 не доставлен."
            continue
        fi
        scp -q "${SSH_OPTS[@]}" -i "$SSH_KEY" "$pem" "root@${ip}:/tmp/bcm-ssl-web.pem" \
            && ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "root@${ip}" "
                [ -f '$WEB_CERT' ] && cp -n '$WEB_CERT' '${WEB_CERT}.bcm-bak'
                cp /tmp/bcm-ssl-web.pem '$WEB_CERT' && chmod 600 '$WEB_CERT'
                if nginx -t 2>/dev/null; then
                    # ⚠️ reload только у ЗАПУЩЕННОГО nginx: пока портал не развёрнут,
                    # bitrix-env держит nginx.service остановленным, и безусловный
                    # reload вернул бы ошибку — серт считался бы неустановленным.
                    systemctl is-active --quiet nginx && systemctl reload nginx || true
                else
                    [ -f '${WEB_CERT}.bcm-bak' ] && cp '${WEB_CERT}.bcm-bak' '$WEB_CERT' \
                        && { systemctl is-active --quiet nginx && systemctl reload nginx || true; }
                    exit 1
                fi
                rm -f /tmp/bcm-ssl-web.pem" \
            && log "web ${ip}: серт установлен в ${WEB_CERT}, nginx перечитан." \
            || log "web ${ip}: ОШИБКА установки серта (выполнен откат)."
    done
}

# Клиент acme.sh (и dnsapi/ рядом с ним) → на peer-LB, той же версии, что здесь.
_sync_acme_bin() {
    local ip="$1" vdir
    [[ -x "$ACME_BIN" ]] || return 0
    vdir="$(dirname "$ACME_BIN")"
    local -a items=("$(basename "$ACME_BIN")")
    [[ -d "${vdir}/dnsapi" ]] && items+=(dnsapi)
    tar -C "$vdir" -cf - "${items[@]}" 2>/dev/null \
        | ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "root@${ip}" \
            "mkdir -p '$vdir' && tar -C '$vdir' -xf -" \
        || log "peer ${ip}: не удалось передать acme.sh (peer скачает его сам при продлении)."
}

# Есть ли в состоянии acme выпущенные сертификаты (конфиги доменов).
_has_acme_certs() {
    compgen -G "${ACME_HOME}/*/*.conf" >/dev/null 2>&1
}

# ──── Деплой выпущенного серта: локально + на peer-LB + web-ноды ──────────────
deploy() {
    [[ -z "$DOMAIN" ]] && { log "ОШИБКА: DOMAIN не задан."; return 1; }
    local fc="${ACME_HOME}/deploy/${DOMAIN}.fullchain.pem"
    local key="${ACME_HOME}/deploy/${DOMAIN}.key.pem"
    [[ -s "$fc" && -s "$key" ]] || { log "ОШИБКА: нет ${fc} / ${key} (сначала --issue)."; return 1; }

    local pem
    pem=$(mktemp /tmp/bcm-ssl.XXXXXX)
    cat "$fc" "$key" > "$pem"
    chmod 600 "$pem"

    # Peer-LB первыми (на них трафика нет/меньше), локальный — последним.
    local ip
    for ip in $(_other_peers); do
        if ! _reachable "$ip"; then
            log "peer ${ip} недоступен — серт НЕ доставлен (повторится при следующем продлении)."
            continue
        fi
        scp -q "${SSH_OPTS[@]}" -i "$SSH_KEY" "$pem" "root@${ip}:/tmp/bcm-ssl-deploy.pem" \
            && ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "root@${ip}" \
                "/opt/bcm/bin/lib/ssl_certs.sh --install-pem /tmp/bcm-ssl-deploy.pem '${DOMAIN}'; rm -f /tmp/bcm-ssl-deploy.pem" \
            && log "peer ${ip}: серт установлен." \
            || log "peer ${ip}: ОШИБКА установки серта."
        # Синк состояния acme (учётка/конфиг/reloadcmd): при смене VRRP-master peer
        # продолжит продление той же учёткой, без повторной регистрации.
        tar -C "$ACME_HOME" -cf - . 2>/dev/null \
            | ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "root@${ip}" \
                "mkdir -p '$ACME_HOME' && tar -C '$ACME_HOME' -xf - && chmod 700 '$ACME_HOME'" \
            || log "peer ${ip}: не удалось синкнуть ${ACME_HOME}."
        # И сам клиент acme.sh с dnsapi-хуками: он скачивается только на узел выпуска,
        # а после смены VRRP-master продлевать будет peer — без клиента продление
        # молча не шло бы (ловили вживую: на втором LB acme.sh не было).
        _sync_acme_bin "$ip"
    done

    install_pem "$pem" "$DOMAIN"
    local rc=$?
    [[ $rc -eq 0 ]] && _deploy_to_webs "$pem"
    rm -f "$pem"
    return $rc
}

# ──── Продление (systemd-timer на обоих LB) ───────────────────────────────────
renew() {
    local force="${1:-}"
    [[ -z "$DOMAIN" ]] && { log "renew: DOMAIN не задан — нечего продлевать."; return 0; }
    # Только держатель VIP: challenge всё равно приходит на VIP, а так ещё и нет
    # гонки одновременного выпуска с двух LB. При смене master продление
    # продолжит новый держатель (состояние acme синкается в deploy()).
    if ! _holds_vip; then
        log "renew: VIP ${VIP:-?} не на этом узле — пропуск (продлевает VRRP-master)."
        return 0
    fi
    if [[ ! -x "$ACME_BIN" ]]; then
        # Клиента нет. Если состояние acme с сертификатами здесь есть (пришло синком
        # с другого LB), продлевать обязан этот узел — ставим клиент, а не молчим.
        if ! _has_acme_certs; then
            log "renew: acme.sh не установлен, выпуска ещё не было — пропуск."
            return 0
        fi
        _ensure_acme || { log "renew: ОШИБКА — acme.sh установить не удалось, продление НЕ выполнено."; return 1; }
    fi
    if [[ "$ACME_METHOD" == "dns_cf" ]]; then
        _ensure_dnsapi_cf || { log "renew: ОШИБКА — нет DNS-хука Cloudflare, продление НЕ выполнено."; return 1; }
    fi

    if [[ "$force" == "--force" ]]; then
        _acme --renew -d "$DOMAIN" --force --log "$LOG_FILE"
        local rc=$?
        [[ $rc -eq 0 ]] && log "Принудительное продление ${DOMAIN}: ок." \
                        || log "Принудительное продление ${DOMAIN}: код ${rc}."
        return $rc
    fi

    # --cron: продлит, только если пора; после продления сам запустит reloadcmd (--deploy).
    _acme --cron --log "$LOG_FILE" >/dev/null 2>&1
    local rc=$?
    [[ $rc -eq 0 ]] && log "renew (--cron): ок." || log "renew (--cron): код ${rc} (см. ${LOG_FILE})."
    return $rc
}

# ──── Статус сертификатов в certs dir ─────────────────────────────────────────
status() {
    local p found=0
    for p in "$CERT_DIR"/*.pem; do
        [[ -f "$p" ]] || continue
        found=1
        local end days
        end=$(openssl x509 -in "$p" -noout -enddate 2>/dev/null | cut -d= -f2)
        if openssl x509 -in "$p" -noout -checkend $((30*86400)) >/dev/null 2>&1; then
            days="ok"
        elif openssl x509 -in "$p" -noout -checkend 0 >/dev/null 2>&1; then
            days="<30d!"
        else
            days="ИСТЁК"
        fi
        # Дополнительные имена (SAN, кроме CN) — в том же поле, что и subject: формат
        # строки «файл|subject|срок|флаг» разбирает меню 12, число полей не меняем.
        local subj cn extra
        subj=$(openssl x509 -in "$p" -noout -subject 2>/dev/null | sed 's/^subject=//')
        cn=$(openssl x509 -in "$p" -noout -subject -nameopt RFC2253 2>/dev/null \
             | sed -n 's/.*CN=\([^,]*\).*/\1/p' | tr '[:upper:]' '[:lower:]')
        extra=$(_pem_names "$p" | grep -vxF -- "$cn" | tr '\n' ' ' | sed 's/ $//; s/ /, /g')
        echo "${p}|${subj}${extra:+ (+ ${extra})}|${end}|${days}"
    done
    [[ $found -eq 0 ]] && echo "(в ${CERT_DIR} нет сертификатов)"
    return 0
}

# Под source (tests/ssl_names_test.sh) — только функции, без диспетчера.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --install-pem) shift; install_pem "$@" ;;
        --issue)       shift; issue "${1:-}" ;;
        --deploy)      deploy ;;
        --renew)       shift; renew "${1:-}" ;;
        --status)      status ;;
        *) echo "usage: $0 {--install-pem <pem> [domain]|--issue [--force]|--deploy|--renew [--force]|--status}" >&2
           exit 2 ;;
    esac
fi
