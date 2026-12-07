#!/usr/bin/env bash
# shellcheck disable=SC2034,SC1091,SC2229,SC2015,SC2129,SC2001,SC2155,SC2181
# =============================================================================
# install.sh — Скрипт автоматического развёртывания HA-кластера Bitrix
# =============================================================================
set -euo pipefail

# ──── Определение путей ──────────────────────────────────────────────────────
INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export BCM_BASE_DIR="${INSTALL_DIR}/bcm"
export BCM_LIB_DIR="${BCM_BASE_DIR}/bin/lib"
export BCM_CONF_DIR="/tmp/bcm-install-conf"
export BCM_SSH_KEY="${BCM_CONF_DIR}/cluster_id_rsa"
export BCM_CONF_FILE="${BCM_CONF_DIR}/cluster.conf"
export BCM_INSTALL_SRC="${INSTALL_DIR}/bcm"

# Проверка прав root
if [[ $EUID -ne 0 ]]; then
    echo "Ошибка: Этот скрипт должен быть запущен от root." >&2
    exit 1
fi

# Инициализация логирования
LOG_FILE="/var/log/bcm/install.log"
mkdir -p "$(dirname "$LOG_FILE")"
echo "=== Начало установки $(date) ===" >> "$LOG_FILE"

# Логирование на экран и в файл
log_info() {
    echo -e "\033[1;34m[INFO]\033[0m $*"
    echo "[INFO] $(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"
}

log_ok() {
    echo -e "\033[1;32m[ OK ]\033[0m $*"
    echo "[OK] $(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"
}

log_warn() {
    echo -e "\033[1;33m[WARN]\033[0m $*"
    echo "[WARN] $(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"
}

log_error() {
    echo -e "\033[1;31m[FAIL]\033[0m $*" >&2
    echo "[FAIL] $(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"
}

# Инициализация каталога логирования каждой ноды
NODE_LOGS_DIR="/bcm/logs"

bcm_ssh_exec_logged() {
    local node_name="$1"
    local ip="$2"
    shift 2
    local cmd="$*"

    if [[ "${DRY_RUN:-0}" -eq 1 ]]; then
        log_info "[DRY RUN] ssh root@$ip '$cmd'"
        return 0
    fi

    mkdir -p "$NODE_LOGS_DIR" 2>/dev/null || true
    local log_file="${NODE_LOGS_DIR}/${node_name}.log"

    echo -e "\n=== CMD EXEC AT $(date '+%Y-%m-%d %H:%M:%S') ===" >> "$log_file"
    echo "Command: $cmd" >> "$log_file"
    echo "===============================================" >> "$log_file"

    local exit_code=0
    bcm_ssh_exec "$ip" "$cmd" >> "$log_file" 2>&1 || exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        echo -e "=== ERROR: exit code $exit_code at $(date '+%Y-%m-%d %H:%M:%S') ===" >> "$log_file"
        log_warn "Ошибка при выполнении на $node_name ($ip). См. подробности: ${log_file}"
        return $exit_code
    fi
    return 0
}

# Подключить утилиты, если доступны
if [[ -f "${BCM_LIB_DIR}/bcm_utils.sh" ]]; then
    # shellcheck disable=SC1091
    source "${BCM_LIB_DIR}/bcm_utils.sh"
    # shellcheck disable=SC1091
    source "${BCM_LIB_DIR}/bcm_ssh.sh"
    # Харднинг PXC (firewall по источникам, маска хостов учёток, auth_socket).
    # shellcheck disable=SC1091
    [[ -f "${BCM_LIB_DIR}/bcm_pxc_harden.sh" ]] && source "${BCM_LIB_DIR}/bcm_pxc_harden.sh"
    # Подключаемые модули (портал и прочие расширения) — раскатка после deploy_bcm.
    # shellcheck disable=SC1091
    [[ -f "${BCM_LIB_DIR}/bcm_modules.sh" ]] && source "${BCM_LIB_DIR}/bcm_modules.sh"
    # Наборы logrotate BCM — общие с bcm --update (bcm_post_update.sh).
    # shellcheck disable=SC1091
    source "${BCM_LIB_DIR}/bcm_logrotate.sh"
    # Настройки ProxySQL, которые доводятся и на живых кластерах (bcm_post_update.sh).
    # shellcheck disable=SC1091
    source "${BCM_LIB_DIR}/bcm_proxysql_tune.sh"
fi

# ──── Аргументы командной строки ─────────────────────────────────────────────
ANSWERS_FILE=""
DRY_RUN=0

_print_usage() {
    echo "Использование: $0 [ОПЦИИ]"
    echo "  -a, --answers-file <путь>   Установка в неинтерактивном режиме с файлом ответов"
    echo "  -d, --dry-run               Показать шаги без выполнения реальных изменений"
    echo "  -h, --help                  Справка"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --answers-file|-a)
            ANSWERS_FILE="$2"
            shift 2
            ;;
        --dry-run|-d)
            DRY_RUN=1
            shift
            ;;
        --help|-h)
            _print_usage
            exit 0
            ;;
        *)
            log_error "Неизвестный параметр: $1"
            _print_usage
            exit 1
            ;;
    esac
done

# Переменные для топологии
VIP=""
declare -A LB_IPS=()
declare -A WEB_IPS=()
declare -A PXC_IPS=()
declare -A S3_IPS=()
PXC_WRITER=""
S3_PORT="9000"
S3_ACCESS_KEY=""
S3_SECRET_KEY=""
S3_UPLOAD_BUCKET="bitrix-upload"
# Домен virtual-host для S3: модуль Bitrix «Облачные хранилища» обращается к
# bucket.<домен>; <домен> и bucket.<домен> резолвятся на web-нодах в /etc/hosts на
# S3-VIP, MinIO получает MINIO_DOMAIN=<домен>. По умолчанию не-маршрутизируемый .lab.
S3_VHOST_DOMAIN="s3.bitrix.lab"
# Опционально: выделенный диск под хранилище MinIO на S3-нодах.
# S3_DATA_DISK — одно блочное устройство для ВСЕХ S3-нод (напр. /dev/sdb);
# S3_DATA_DISKS_LIST — пер-нодовые устройства "имя:устройство,..." (приоритет выше).
# Если ничего не задано — данные MinIO лежат на корневой ФС (как раньше).
# S3_DATA_MOUNT — точка монтирования диска (данные в <mount>/data).
# S3_DATA_FS — xfs (рекомендация MinIO) или ext4. S3_DATA_DISK_FORCE=1 — форматировать,
# даже если на устройстве уже есть ФС (⚠️ УНИЧТОЖАЕТ данные).
S3_DATA_DISK=""
S3_DATA_DISKS_LIST=""
declare -A S3_DATA_DISKS=()
S3_DATA_MOUNT="/var/lib/minio"
S3_DATA_FS="xfs"
S3_DATA_DISK_FORCE="0"
PROXYSQL_PORT="6033"
PROXYSQL_ADMIN_PORT="6032"
PROXYSQL_ADMIN_USER="admin"
PROXYSQL_ADMIN_PASS="admin"
PROXYSQL_MONITOR_USER="monitor"
PROXYSQL_MONITOR_PASS="monitorpass"
BITRIX_DB_USER="bitrix"
BITRIX_DB_PASS="bitrixpass"
# Разделение чтений: SELECT портала на реплики PXC (пользователь ProxySQL
# <BITRIX_DB_USER>_ro + класс подключения BCM в .settings.php), записи на writer.
# 1 — включить, иначе все запросы на writer. Переключается и после установки (bcm 4 → 8).
DB_READ_SPLIT="1"
WEB_VRID="56"
# Redis-хранилище сессий (HA: master-replica + плавающий VIP)
SESSION_VIP=""
SESSION_REDIS_PORT="6380"
SESSION_VRID="57"
SESSION_REDIS_MAXMEM="256mb"
# Общий Redis для каналов Push&Pull (HA: master-replica + плавающий PUSH_VIP) —
# чтобы push работал active-active (сообщение с любой ноды доходит до подписчика на
# любой). Пусто PUSH_REDIS_VIP → шаг пропускается.
PUSH_REDIS_VIP=""
PUSH_REDIS_PORT="6381"
PUSH_VRID="58"
PUSH_REDIS_MAXMEM="512mb"
# Общий Redis под кэш Bitrix (managed_cache + cache) — HA master-replica + плавающий
# CACHE_VIP. Делает кэш общим между web-нодами (консистентная инвалидация по тегам).
# Пусто CACHE_REDIS_VIP → шаг пропускается.
CACHE_REDIS_VIP=""
CACHE_REDIS_PORT="6382"
CACHE_VRID="59"
CACHE_REDIS_MAXMEM="1024mb"
# Домен портала — на web-нодах резолвится в 127.0.0.1, чтобы серверные self-запросы
# (Bitrix «Проверка системы»: site_check_exec и т.п.) шли на ЛОКАЛЬНУЮ ноду, а не
# через VIP/LB на случайную (где временного файла нет → 404). Пусто → шаг пропускается.
PORTAL_DOMAIN=""
# SSL: TLS терминируется на HAProxy (LB), серт — /etc/haproxy/certs/ на обоих LB.
# LE_EMAIL — учётка Let's Encrypt (пусто → выпуск только вручную из меню 12);
# FORCE_HTTPS=1 — сразу включить редирект 80→443 (нужен реальный серт, иначе
# браузеры упрутся в self-signed заглушку — обычно включают позже из меню 12).
LE_EMAIL=""
FORCE_HTTPS="0"
ACME_HTTP_PORT="8402"   # порт standalone-ответчика acme.sh на LB (acme_backend)
HAPROXY_STATS_PORT="8404" # порт статистики HAProxy (bind в haproxy.cfg, метка SELinux)
# Резервное копирование в MinIO кластера (бакет с versioning + lifecycle).
# Первая линия — свой S3 (защита от ошибок оператора/отказа ноды); offsite-копия
# на внешний сервер — отдельным шагом (см. CLAUDE.md / меню 13).
BACKUP_BUCKET="bitrix-backups"
BACKUP_RETENTION_DAYS="14"
BACKUP_ENC_KEY=""
ROOT_PASSWORD=""

# Списки имен узлов
LB_NODES=()
WEB_NODES=()
PXC_NODES=()
S3_NODES=()

# ──── Слой S3 — опционален ───────────────────────────────────────────────────
# Пустой S3_NODES = кластер разворачивается без объектного хранилища: MinIO не
# ставится, S3-фронт HAProxy не рендерится, бэкапы в S3 не настраиваются, /upload
# остаётся на дисках web-нод. Допустимы только 0 (выключен) или 2+ нод (site
# replication); одна нода дала бы хранилище без отказоустойчивости — единственная
# точка отказа для ВСЕХ пользовательских файлов портала.
s3_enabled() {
    [[ ${#S3_NODES[@]} -gt 0 ]]
}

# ──── Чтение уже существующего cluster.conf ──────────────────────────────────
# Нужно там, где повторный прогон обязан УВИДЕТЬ то, что настроили после установки
# (внешний бакет, режим зеркала). Секция-aware: одноимённые ключи есть в разных
# секциях (mode= и в [cluster], и в [ssl]).
_conf_read_key() {
    local section="$1" key="$2"
    [[ -r "$BCM_CONF_FILE" ]] || return 0
    awk -v sec="[${section}]" -v key="$key" '
        /^\[/{ inc = ($0 == sec) }
        inc && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            sub(/^[^=]*=[[:space:]]*/, ""); gsub(/[[:space:]]/, ""); print; exit
        }
    ' "$BCM_CONF_FILE" 2>/dev/null
}

# Секция целиком (с заголовком и комментариями) — для переноса в новый конфиг.
_conf_read_section() {
    local section="$1"
    [[ -r "$BCM_CONF_FILE" ]] || return 0
    awk -v sec="[${section}]" '
        /^\[/{ inc = ($0 == sec); if (inc) { print; next } }
        inc { print }
    ' "$BCM_CONF_FILE" 2>/dev/null
}

# ХРАНИЛИЩЕ для /upload доступно: свой слой S3 либо внешний бакет провайдера
# ([s3_upload], пишет bcm_s3_external.sh). Своих нод для облачного /upload не нужно.
s3_storage_enabled() {
    s3_enabled && return 0
    [[ -n "$(_conf_read_key s3_upload endpoint)" && -n "$(_conf_read_key s3_upload bucket)" ]]
}

# ──── Зеркало /upload между web-нодами: auto | on | off ──────────────────────
# Один предикат на install.sh, меню 6 и lsyncd_role.sh (см. bcm_config.sh::
# bcm_upload_mirror_wanted). auto — зеркало держим, пока нет хранилища для /upload;
# on — держим всегда, в том числе вместе с S3 (в бакет уходит только то, что попало
# под FILE_RULES; статика модулей и старые файлы остаются на дисках и обязаны быть
# на ВСЕХ нодах); off — не держим. ⚠️ Зеркало включено ⇒ основной lsyncd /upload
# НЕ синкает: одно дерево не должны толкать два инстанса.
upload_mirror_mode() {
    local m; m="$(_conf_read_key lsyncd upload_mirror | tr '[:upper:]' '[:lower:]')"
    case "$m" in
        on|yes|y|1)  echo on  ;;
        off|no|n|0)  echo off ;;
        *)           echo auto ;;
    esac
}

upload_mirror_wanted() {
    case "$(upload_mirror_mode)" in
        on)  return 0 ;;
        off) return 1 ;;
        *)   ! s3_storage_enabled ;;
    esac
}

# Последствия установки без S3 — оператор должен их видеть при каждом прогоне.
warn_s3_disabled() {
    log_warn "Слой S3 не задан — кластер ставится БЕЗ объектного хранилища."
    log_warn "  • /upload остаётся на дисках web-нод. Файлы зеркалятся между нодами"
    log_warn "    отдельным lsyncd-инстансом (configure_lsyncd_upload_mirror), но это"
    log_warn "    репликация, а не бэкап: удаления не зеркалятся, а файл, принятый за"
    log_warn "    секунды до отказа ноды, доехать до пиров не успевает."
    log_warn "  • Резервное копирование не настраивается: нет целевого хранилища"
    log_warn "    (меню 13 сообщит об этом, таймеры bcm-backup-* не ставятся)."
    log_warn "  • Меню 11 «Облачное хранилище /upload» предложит подключить ВНЕШНИЙ бакет:"
    log_warn "    для облачного /upload свои S3-ноды не нужны, достаточно доступа к бакету."
    log_info "Варианты: добавить 2+ S3-нод и повторить install.sh; либо подключить внешний"
    log_info "бакет провайдера через меню 11. В обоих случаях зеркало /upload по умолчанию"
    log_info "снимается (режим auto) — чтобы оставить его вместе с S3, меню 6 → 10 (режим on)."
    log_info "Бэкапы до появления хранилища — внешними средствами."
}

# ──── Утилиты валидации ──────────────────────────────────────────────────────
valid_ip() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS='.'
        read -ra parts <<< "$ip"
        for part in "${parts[@]}"; do
            if [[ "$part" -lt 0 || "$part" -gt 255 ]]; then
                return 1
            fi
        done
        return 0
    fi
    return 1
}

check_port22() {
    local ip="$1"
    timeout 3 bash -c "</dev/tcp/${ip}/22" &>/dev/null
}

# ──── Подстановка многострочного блока в шаблон ──────────────────────────────
# render_multiline <file> <placeholder> <value>
# value может содержать экранированные \n (как в исходных backend-списках).
# Реализовано на awk через index/substr — не интерпретирует спецсимволы
# (в отличие от sub/python с конкатенацией строк), поэтому безопасно для любых
# имён узлов и IP.
render_multiline() {
    local file="$1"
    local placeholder="$2"
    local value="$3"
    local tmp valf
    tmp=$(mktemp)
    valf=$(mktemp)
    # Превратить литералы \n в реальные переводы строк
    printf '%b' "$value" > "$valf"
    awk -v ph="$placeholder" -v vf="$valf" '
        BEGIN { n = 0; while ((getline l < vf) > 0) lines[n++] = l }
        {
            p = index($0, ph)
            if (p > 0) {
                pre = substr($0, 1, p - 1)
                suf = substr($0, p + length(ph))
                if (n == 0) { print pre suf; next }
                for (i = 0; i < n; i++)
                    print (i == 0 ? pre : "") lines[i] (i == n - 1 ? suf : "")
            } else {
                print
            }
        }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
    rm -f "$valf"
}

# ──── Подстановка одиночного значения в шаблон ───────────────────────────────
# render_value <file> <placeholder> <value>
# Литеральная замена: значение НЕ интерпретируется как regex/замена sed, поэтому
# безопасно для паролей и ключей с любыми символами (/, &, \, $, кавычки и т.п.).
# В отличие от sed "s/.../$val/g" (ломается на '/', '&', '\') и awk -v (обрабатывает
# escape-последовательности) — значение передаётся через ENVIRON литерально.
render_value() {
    local file="$1"
    local placeholder="$2"
    local tmp
    tmp=$(mktemp)
    BCM_RV_VAL="$3" awk -v ph="$placeholder" '
        BEGIN { val = ENVIRON["BCM_RV_VAL"] }
        {
            out = ""; line = $0; plen = length(ph)
            while ((p = index(line, ph)) > 0) {
                out = out substr(line, 1, p - 1) val
                line = substr(line, p + plen)
            }
            print out line
        }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
}

# ──── Криптослучайная hex-строка ─────────────────────────────────────────────
# _bcm_rand_hex <nbytes> → 2*nbytes hex-символов из CSPRNG.
# Никогда не возвращает предсказуемую константу: openssl → /dev/urandom →
# (крайний резерв) sha256 от энтропии процесса. Прежние fallback'и вида
# "minio$(date +%s)"/"sessvrrp" были угадываемыми и одинаковыми между установками.
_bcm_rand_hex() {
    local n="${1:-16}" hex=""
    hex=$(openssl rand -hex "$n" 2>/dev/null) || hex=""
    if [[ -z "$hex" ]]; then
        hex=$(head -c "$n" /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
    fi
    if [[ -z "$hex" ]]; then
        hex=$(printf '%s' "${RANDOM}${RANDOM}$(date +%s%N)$$" \
              | sha256sum 2>/dev/null | cut -c1-$((n * 2)))
    fi
    printf '%s' "$hex"
}

# ──── Ограничение порта password-less redis файрволом ────────────────────────
# _bcm_redis_firewall <ip> <port> <label>
# Инстансы redis (сессии/push/cache) слушают bind 0.0.0.0 БЕЗ пароля (VIP плавающий,
# его нельзя перечислить в bind). Единственная защита — firewalld до web-пиров.
# Если firewalld неактивен — инстанс открыт без аутентификации: НЕ молчим, а громко
# предупреждаем (раньше блок просто пропускался и redis оставался публичным).
_bcm_redis_firewall() {
    local ip="$1" port="$2" label="$3"
    if bcm_ssh_exec "$ip" "systemctl is-active firewalld &>/dev/null"; then
        local peer pip
        for peer in "${WEB_NODES[@]}"; do
            pip="${WEB_IPS[$peer]}"
            if ! bcm_ssh_exec "$ip" "firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=${pip} port port=${port} protocol=tcp accept'" >/dev/null 2>&1; then
                log_warn "  ${label}: не удалось добавить firewall-правило для пира ${pip} на ${ip}."
            fi
        done
        bcm_ssh_exec "$ip" "firewall-cmd --reload" >/dev/null 2>&1 || true
    else
        log_warn "  ⚠ ${label} на ${ip}: firewalld НЕ активен. Redis слушает 0.0.0.0 БЕЗ пароля и"
        log_warn "    сейчас доступен любому, кто дотянется до порта ${port}. Включите firewalld"
        log_warn "    (или ограничьте порт ${port} до web-узлов внешним МСЭ) перед эксплуатацией."
    fi
}

# ──── Проверка надёжности секретов ───────────────────────────────────────────
# Блокирует установку с пустыми/дефолтными паролями (admin/monitorpass/bitrixpass/
# плейсхолдеры CHANGE_ME_*). Для лаборатории осознанно обходится через
# BCM_ALLOW_WEAK_PASSWORDS=1. Так прод по умолчанию защищён, а лаба не заблокирована.
validate_secrets() {
    local weak=0 v label
    _check_secret() {
        local val="$1"; label="$2"; shift 2
        if [[ -z "$val" ]]; then
            log_error "Пароль «${label}» пустой — задайте надёжное значение."
            return 1
        fi
        local w
        for w in "$@"; do
            if [[ "$val" == "$w" ]]; then
                log_error "Пароль «${label}» = небезопасное значение по умолчанию ('${w}')."
                return 1
            fi
        done
        [[ ${#val} -lt 8 ]] && log_warn "Пароль «${label}» короче 8 символов — рекомендуется длиннее."
        return 0
    }
    _check_secret "$PROXYSQL_ADMIN_PASS"   "ProxySQL admin"   admin CHANGE_ME_ADMIN_PASS   || weak=1
    _check_secret "$PROXYSQL_MONITOR_PASS" "ProxySQL monitor" monitorpass CHANGE_ME_MONITOR_PASS || weak=1
    _check_secret "$BITRIX_DB_PASS"        "Bitrix DB"        bitrixpass CHANGE_ME_DB_PASS || weak=1

    if [[ $weak -eq 1 ]]; then
        if [[ "${BCM_ALLOW_WEAK_PASSWORDS:-0}" == "1" ]]; then
            log_warn "BCM_ALLOW_WEAK_PASSWORDS=1 — продолжаю несмотря на слабые пароли (НЕ для прод!)."
        else
            log_error "Обнаружены слабые/дефолтные пароли. Укажите надёжные значения в файле ответов."
            log_error "Осознанно обойти (только лаборатория): BCM_ALLOW_WEAK_PASSWORDS=1 bash install.sh ..."
            exit 1
        fi
    fi
}

# ──── Таймзона web-нод для MySQL/ProxySQL ────────────────────────────────────
# Bitrix требует совпадения времени БД и web-сервера. Берём смещение первой web-ноды
# (источник портала) через `date +%z` (напр. +0500) и приводим к формату MySQL
# '+05:00'. При недоступности — fallback '+00:00'. Так PXC/ProxySQL выставляются
# под web автоматически, без хардкода и без правок OS-таймзоны db-нод.
_bcm_web_timezone() {
    local tz=""
    if [[ ${#WEB_NODES[@]} -gt 0 ]]; then
        tz=$(bcm_ssh_exec "${WEB_IPS[${WEB_NODES[0]}]}" "date +%z" 2>/dev/null | tr -d '[:space:]') || true
    fi
    if [[ "$tz" =~ ^[+-][0-9]{4}$ ]]; then
        printf '%s:%s' "${tz:0:3}" "${tz:3:2}"
    else
        printf '+00:00'
    fi
}

# ──── Состояние узла Galera/PXC ──────────────────────────────────────────────
# Запрос выполняется локально на узле через сокет (root без пароля),
# поэтому пароли в командной строке/логах не светятся.
pxc_wsrep_var() {
    local ip="$1"
    local var="$2"
    bcm_ssh_exec "$ip" \
        "mysql -N -e \"SHOW STATUS LIKE '${var}'\" 2>/dev/null | awk '{print \$2}'" \
        | tr -d '[:space:]'
}

# Узел является рабочим первичным компонентом кластера?
pxc_is_primary() {
    local ip="$1"
    [[ "$(pxc_wsrep_var "$ip" wsrep_cluster_status)" == "Primary" \
       && "$(pxc_wsrep_var "$ip" wsrep_ready)" == "ON" ]]
}

# Дождаться, пока узел войдёт в кластер и синхронизируется (Synced).
# pxc_wait_synced <ip> [timeout_sec]
pxc_wait_synced() {
    local ip="$1"
    local timeout="${2:-300}"
    local waited=0
    while (( waited < timeout )); do
        if [[ "$(pxc_wsrep_var "$ip" wsrep_local_state_comment)" == "Synced" ]]; then
            return 0
        fi
        sleep 5
        (( waited += 5 ))
    done
    return 1
}

# ──── Интерактивный сбор топологии ───────────────────────────────────────────
collect_topology_interactive() {
    echo -e "\033[1;36m=================================================="
    echo "  Buoyant Cluster Management for bitrix-env — Интерактивная настройка"
    echo -e "==================================================\033[0m"
    echo

    # 1. VIP
    while true; do
        read -r -p "Введите виртуальный IP (VIP) кластера: " VIP
        if valid_ip "$VIP"; then
            break
        else
            log_warn "Неверный формат IP-адреса. Попробуйте еще раз."
        fi
    done

    # 2. LB ноды
    local count_lb=0
    while true; do
        read -r -p "Введите количество LB-нод (минимум 2): " count_lb
        if [[ "$count_lb" =~ ^[0-9]+$ && "$count_lb" -ge 2 ]]; then
            break
        else
            log_warn "Минимум 2 LB-ноды необходимы для отказоустойчивости."
        fi
    done
    for ((i=1; i<=count_lb; i++)); do
        local name ip
        read -r -p "Введите имя для LB-ноды #$i (например, lb0$i): " name
        while true; do
            read -r -p "Введите IP для LB-ноды $name: " ip
            if valid_ip "$ip"; then
                LB_IPS["$name"]="$ip"
                LB_NODES+=("$name")
                break
            else
                log_warn "Неверный формат IP-адреса."
            fi
        done
    done

    # 3. WEB ноды
    local count_web=0
    while true; do
        read -r -p "Введите количество WEB-нод (минимум 2): " count_web
        if [[ "$count_web" =~ ^[0-9]+$ && "$count_web" -ge 2 ]]; then
            break
        else
            log_warn "Минимум 2 WEB-ноды необходимы для отказоустойчивости."
        fi
    done
    for ((i=1; i<=count_web; i++)); do
        local name ip
        read -r -p "Введите имя для WEB-ноды #$i (например, web0$i): " name
        while true; do
            read -r -p "Введите IP для WEB-ноды $name: " ip
            if valid_ip "$ip"; then
                WEB_IPS["$name"]="$ip"
                WEB_NODES+=("$name")
                break
            else
                log_warn "Неверный формат IP-адреса."
            fi
        done
    done

    # 4. PXC ноды
    local count_pxc=0
    while true; do
        read -r -p "Введите количество PXC-нод (минимум 3, должно быть нечетным): " count_pxc
        if [[ "$count_pxc" =~ ^[0-9]+$ && "$count_pxc" -ge 3 ]]; then
            if (( count_pxc % 2 != 0 )); then
                break
            else
                log_warn "Количество узлов PXC должно быть нечетным для кворума Galera."
            fi
        else
            log_warn "Минимум 3 PXC-ноды необходимы для кворума."
        fi
    done
    for ((i=1; i<=count_pxc; i++)); do
        local name ip
        read -r -p "Введите имя для PXC-ноды #$i (например, db0$i): " name
        while true; do
            read -r -p "Введите IP для PXC-ноды $name: " ip
            if valid_ip "$ip"; then
                PXC_IPS["$name"]="$ip"
                PXC_NODES+=("$name")
                break
            else
                log_warn "Неверный формат IP-адреса."
            fi
        done
    done

    # Выбор писателя
    while true; do
        read -r -p "Какой узел будет основным писателем (initial writer)? Выберите из [ ${PXC_NODES[*]} ]: " PXC_WRITER
        local found=0
        for node in "${PXC_NODES[@]}"; do
            if [[ "$node" == "$PXC_WRITER" ]]; then
                found=1
                break
            fi
        done
        if [[ $found -eq 1 ]]; then
            break
        else
            log_warn "Имя узла не найдено в списке PXC нод."
        fi
    done

    # 5. S3 ноды (слой опционален: 0 — без объектного хранилища)
    local count_s3=0
    echo
    log_info "Слой S3 (MinIO) — объектное хранилище для /upload и бэкапов. Он ОПЦИОНАЛЕН:"
    log_info "  без него /upload остаётся на дисках web-нод, а бэкапы в S3 не настраиваются"
    log_info "  (подробности — в предупреждении после ввода топологии)."
    while true; do
        read -r -p "Введите количество S3-нод (0 — без S3, иначе минимум 2): " count_s3
        if [[ "$count_s3" =~ ^[0-9]+$ && ( "$count_s3" -eq 0 || "$count_s3" -ge 2 ) ]]; then
            break
        else
            log_warn "Допустимо 0 (слой отключён) либо 2+ (site replication для отказоустойчивости)."
        fi
    done
    if [[ "$count_s3" -eq 0 ]]; then
        log_warn "Слой S3 отключён — вопросы про MinIO пропущены."
    else
        for ((i=1; i<=count_s3; i++)); do
            local name ip
            read -r -p "Введите имя для S3-ноды #$i (например, s3-0$i): " name
            while true; do
                read -r -p "Введите IP для S3-ноды $name: " ip
                if valid_ip "$ip"; then
                    S3_IPS["$name"]="$ip"
                    S3_NODES+=("$name")
                    break
                else
                    log_warn "Неверный формат IP-адреса."
                fi
            done
        done

        read -r -p "Введите порт MinIO (по умолчанию 9000): " S3_PORT
        S3_PORT="${S3_PORT:-9000}"

        read -r -p "Введите access key MinIO (root user, по умолчанию minioadmin): " S3_ACCESS_KEY
        S3_ACCESS_KEY="${S3_ACCESS_KEY:-minioadmin}"

        read -r -s -p "Введите secret key MinIO (Enter — сгенерировать случайный): " S3_SECRET_KEY
        echo
        if [[ -z "$S3_SECRET_KEY" ]]; then
            S3_SECRET_KEY="$(_bcm_rand_hex 16)"
            log_info "Сгенерирован случайный secret key MinIO."
        fi

        read -r -p "Введите S3 vhost-домен для модуля «Облачные хранилища» (по умолчанию ${S3_VHOST_DOMAIN}): " _s3_vh
        S3_VHOST_DOMAIN="${_s3_vh:-$S3_VHOST_DOMAIN}"

        # Опционально: выделенный диск под хранилище MinIO (общий для всех S3-нод).
        read -r -p "Выделенный диск под хранилище MinIO на S3-нодах (напр. /dev/sdb; Enter — корневая ФС): " S3_DATA_DISK
        if [[ -n "$S3_DATA_DISK" ]]; then
            read -r -p "  Точка монтирования (по умолчанию ${S3_DATA_MOUNT}): " _s3_mnt
            S3_DATA_MOUNT="${_s3_mnt:-$S3_DATA_MOUNT}"
            read -r -p "  Файловая система xfs|ext4 (по умолчанию ${S3_DATA_FS}): " _s3_fs
            S3_DATA_FS="${_s3_fs:-$S3_DATA_FS}"
            read -r -p "  Форматировать, даже если на диске уже есть ФС? (УНИЧТОЖИТ данные) [y/N]: " _s3_force
            [[ "$_s3_force" =~ ^[Yy]$ ]] && S3_DATA_DISK_FORCE="1" || S3_DATA_DISK_FORCE="0"
        fi
    fi

    read -r -p "Введите порт ProxySQL (по умолчанию 6033): " PROXYSQL_PORT
    PROXYSQL_PORT="${PROXYSQL_PORT:-6033}"

    read -r -p "Введите порт администрирования ProxySQL (по умолчанию 6032): " PROXYSQL_ADMIN_PORT
    PROXYSQL_ADMIN_PORT="${PROXYSQL_ADMIN_PORT:-6032}"

    read -r -s -p "Введите пароль администратора ProxySQL (HG_ADMIN): " PROXYSQL_ADMIN_PASS
    echo
    PROXYSQL_ADMIN_PASS="${PROXYSQL_ADMIN_PASS:-admin}"

    read -r -s -p "Введите пароль пользователя мониторинга ProxySQL: " PROXYSQL_MONITOR_PASS
    echo
    PROXYSQL_MONITOR_PASS="${PROXYSQL_MONITOR_PASS:-monitorpass}"

    read -r -p "Введите имя пользователя БД Bitrix (по умолчанию bitrix): " BITRIX_DB_USER
    BITRIX_DB_USER="${BITRIX_DB_USER:-bitrix}"

    read -r -s -p "Введите пароль пользователя БД Bitrix: " BITRIX_DB_PASS
    echo

    read -r -p "Разделять чтения (SELECT портала → реплики PXC, записи → writer)? [Y/n]: " _read_split
    [[ "$_read_split" =~ ^[Nn] ]] && DB_READ_SPLIT="0" || DB_READ_SPLIT="1"

    read -r -p "Введите Keepalived VRID для WEB-нод (по умолчанию 56): " WEB_VRID
    WEB_VRID="${WEB_VRID:-56}"

    # Redis-хранилище сессий: общий стор, чтобы сессии переживали переключение web-нод
    echo
    log_info "Redis-хранилище сессий (клиенты не теряют сессию при переключении нод)."
    while true; do
        read -r -p "VIP для redis-сессий (свободный IP; пусто — пропустить настройку): " SESSION_VIP
        if [[ -z "$SESSION_VIP" ]]; then
            log_warn "Настройка redis-сессий будет пропущена."
            break
        elif valid_ip "$SESSION_VIP"; then
            break
        else
            log_warn "Неверный формат IP."
        fi
    done
    if [[ -n "$SESSION_VIP" ]]; then
        read -r -p "Порт redis-сессий (по умолчанию 6380): " SESSION_REDIS_PORT
        SESSION_REDIS_PORT="${SESSION_REDIS_PORT:-6380}"
        read -r -p "Keepalived VRID для VIP сессий (по умолчанию 57): " SESSION_VRID
        SESSION_VRID="${SESSION_VRID:-57}"
        read -r -p "maxmemory redis-сессий (по умолчанию 256mb): " SESSION_REDIS_MAXMEM
        SESSION_REDIS_MAXMEM="${SESSION_REDIS_MAXMEM:-256mb}"
    fi

    while true; do
        read -r -s -p "Введите общий пароль root для подключения к узлам: " ROOT_PASSWORD
        echo
        if [[ -n "$ROOT_PASSWORD" ]]; then
            break
        else
            log_warn "Пароль root не может быть пустым."
        fi
    done
}

# ──── Загрузка файла ответов ─────────────────────────────────────────────────
load_answers_file() {
    log_info "Загрузка ответов из файла $ANSWERS_FILE..."
    if [[ ! -f "$ANSWERS_FILE" ]]; then
        log_error "Файл ответов не найден: $ANSWERS_FILE"
        exit 1
    fi
    # Безопасный разбор KEY=VALUE без source: значения берутся литерально, bash их
    # НЕ выполняет и НЕ раскрывает — пароли с $, {}, бэктиками, ! и т.п. работают.
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"          # ltrim
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" != *=* ]] && continue
        key="${line%%=*}"
        key="${key//[[:space:]]/}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        val="${line#*=}"
        val="${val#"${val%%[![:space:]]*}"}"             # ltrim значения
        if [[ "$val" == \"* ]]; then
            val="${val#\"}"; val="${val%%\"*}"           # содержимое первой пары "..."
        elif [[ "$val" == \'* ]]; then
            val="${val#\'}"; val="${val%%\'*}"           # содержимое первой пары '...'
        else
            val="${val%%#*}"                              # отрезать inline-комментарий
            val="${val%"${val##*[![:space:]]}"}"         # rtrim
        fi
        printf -v "$key" '%s' "$val"
    done < "$ANSWERS_FILE"

    # Преобразование списков
    local IFS=','
    read -ra LB_NODES <<< "${LB_NODES:-}"
    read -ra WEB_NODES <<< "${WEB_NODES:-}"
    read -ra PXC_NODES <<< "${PXC_NODES:-}"
    read -ra S3_NODES <<< "${S3_NODES:-}"

    # Парсинг пар Name:IP
    local pair
    for pair in ${LB_IPS_LIST:-}; do
        LB_IPS["${pair%%:*}"]="${pair#*:}"
    done
    for pair in ${WEB_IPS_LIST:-}; do
        WEB_IPS["${pair%%:*}"]="${pair#*:}"
    done
    for pair in ${PXC_IPS_LIST:-}; do
        PXC_IPS["${pair%%:*}"]="${pair#*:}"
    done
    for pair in ${S3_IPS_LIST:-}; do
        S3_IPS["${pair%%:*}"]="${pair#*:}"
    done
    # Пер-нодовые выделенные диски MinIO (опционально): "имя:устройство,..."
    for pair in ${S3_DATA_DISKS_LIST:-}; do
        S3_DATA_DISKS["${pair%%:*}"]="${pair#*:}"
    done
}

# ──── Проверка связи ─────────────────────────────────────────────────────────
validate_connectivity() {
    log_info "Проверка доступности узлов и пароля root..."
    local all_nodes=()
    for name in "${LB_NODES[@]}" "${WEB_NODES[@]}" "${PXC_NODES[@]}" "${S3_NODES[@]}"; do
        all_nodes+=("$name")
    done

    # Установить sshpass, если не установлен — он обязателен для первичной раскатки ключей
    if ! command -v sshpass &>/dev/null; then
        dnf install -y sshpass || yum install -y sshpass || apt-get install -y sshpass || true
    fi
    if ! command -v sshpass &>/dev/null; then
        log_error "Не удалось установить sshpass. Он обязателен для проверки пароля root и раскатки SSH-ключей."
        log_error "Установите его вручную и повторите запуск."
        exit 1
    fi

    for name in "${all_nodes[@]}"; do
        local ip=""
        if [[ -n "${LB_IPS[$name]:-}" ]]; then ip="${LB_IPS[$name]}"; fi
        if [[ -n "${WEB_IPS[$name]:-}" ]]; then ip="${WEB_IPS[$name]}"; fi
        if [[ -n "${PXC_IPS[$name]:-}" ]]; then ip="${PXC_IPS[$name]}"; fi
        if [[ -n "${S3_IPS[$name]:-}" ]]; then ip="${S3_IPS[$name]}"; fi

        log_info "Проверка связи с $name ($ip)..."
        if ! check_port22 "$ip"; then
            log_error "Узел $name ($ip) недоступен по порту 22 (SSH). Проверьте сеть."
            exit 1
        fi

        # accept-new: host-ключ принимается при ПЕРВОМ контакте (TOFU) и запоминается;
        # при последующих запусках подменённый ключ уже будет отвергнут (защита от MITM
        # при повторной раскатке). ⚠️ Остаточный риск: на самом первом подключении пароль
        # root уходит на непроверенный хост — для гарантии сверяйте отпечаток узла
        # out-of-band перед первым install в недоверенной сети.
        if ! timeout 5 sshpass -p "$ROOT_PASSWORD" ssh -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new "root@${ip}" "echo 1" &>/dev/null; then
            log_error "Не удалось подключиться к $name ($ip) с указанным паролем root."
            exit 1
        fi
    done
    log_ok "Связь со всеми узлами успешно проверена."
}

# ──── Защита от даунгрейда BCM ────────────────────────────────────────────────
# install.sh раскатывает bcm/ из ЛОКАЛЬНОЙ копии (BCM_INSTALL_SRC). Если на нодах
# уже стоит БОЛЕЕ НОВЫЙ BCM (например, после `bcm --update`), повторный install из
# старой копии ОТКАТИЛ БЫ инструментарий. Проверяем РАНО — до любых изменений
# (до write_conf) — и фейлимся, если хоть одна нода новее источника.
# Осознанный откат: BCM_ALLOW_DOWNGRADE=1.
check_bcm_no_downgrade() {
    local src_ver
    src_ver="$(tr -d '[:space:]' < "${BCM_INSTALL_SRC}/VERSION" 2>/dev/null || true)"
    [[ -z "$src_ver" ]] && return 0   # в источнике нет VERSION — сравнивать не с чем

    local name ip node_ver newer found_newer=0
    for name in "${LB_NODES[@]}" "${WEB_NODES[@]}" "${PXC_NODES[@]}" "${S3_NODES[@]}"; do
        ip=""
        [[ -n "${LB_IPS[$name]:-}" ]]  && ip="${LB_IPS[$name]}"
        [[ -n "${WEB_IPS[$name]:-}" ]] && ip="${WEB_IPS[$name]}"
        [[ -n "${PXC_IPS[$name]:-}" ]] && ip="${PXC_IPS[$name]}"
        [[ -n "${S3_IPS[$name]:-}" ]]  && ip="${S3_IPS[$name]}"
        [[ -z "$ip" ]] && continue
        # ⚠️ || true ОБЯЗАТЕЛЕН: на ДОБАВЛЯЕМОЙ (свежей) ноде /opt/bcm/VERSION ещё нет →
        # удалённый cat выходит с 1, и под set -euo pipefail non-zero substitution убил бы
        # install.sh БЕЗ сообщения (ловили вживую при добавлении web03). Пустой node_ver
        # ниже трактуется как «свежая нода» (пропуск), что и нужно.
        node_ver="$(timeout 8 sshpass -p "$ROOT_PASSWORD" ssh -o ConnectTimeout=4 \
            -o StrictHostKeyChecking=accept-new "root@${ip}" \
            "cat /opt/bcm/VERSION 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ -z "$node_ver" || "$node_ver" == "$src_ver" ]] && continue
        newer="$(printf '%s\n%s\n' "$src_ver" "$node_ver" | sort -V | tail -1)"
        if [[ "$newer" == "$node_ver" ]]; then
            found_newer=1
            log_warn "На ${name} (${ip}) установлен BCM ${node_ver} — НОВЕЕ раскатываемого ${src_ver}."
        fi
    done

    if [[ "$found_newer" -eq 1 ]]; then
        if [[ "${BCM_ALLOW_DOWNGRADE:-0}" == "1" ]]; then
            log_warn "BCM_ALLOW_DOWNGRADE=1 — продолжаю, ИНСТРУМЕНТАРИЙ BCM будет ОТКАЧЕН до ${src_ver}."
        else
            log_error "Повторный install ОТКАТИЛ БЫ инструментарий BCM на более старую версию (${src_ver})."
            log_error "Обновите управляющую копию до актуального релиза (скачайте tarball релиза или 'git pull') и повторите."
            log_error "Если откат осознанный — запустите с BCM_ALLOW_DOWNGRADE=1."
            exit 1
        fi
    fi
}

# ──── Запись cluster.conf ────────────────────────────────────────────────────
write_conf() {
    local target_conf="${BCM_CONF_FILE}"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] Запись конфигурации в $target_conf"
        return
    fi
    # ⚠️ Конфиг перезаписывается ЦЕЛИКОМ, поэтому всё, что настраивается ПОСЛЕ
    # установки, обязано быть считано до перезаписи и перенесено в новый файл:
    #   • [s3_upload] внешнего провайдера (меню 11 → подключить внешнее S3) —
    #     своего слоя S3 нет, и без переноса кластер «забыл» бы хранилище;
    #   • [lsyncd] upload_mirror — явное решение оператора по зеркалу /upload.
    local preserved_s3="" preserved_backup="" preserved_alt_names mirror_mode
    mirror_mode="$(upload_mirror_mode)"
    #   • [ssl] alt_names — дополнительные имена сертификата Let's Encrypt (меню 12 → 3):
    #     без переноса следующий выпуск из меню молча убрал бы их из сертификата.
    preserved_alt_names="$(_conf_read_key ssl alt_names)"
    if [[ "$(_conf_read_key s3_upload provider)" == "external" ]]; then
        preserved_s3="$(_conf_read_section s3_upload)"
        log_info "Внешнее S3-хранилище в cluster.conf сохраняется при перезаписи."
    fi
    # [backup] после установки настраивают из меню 13 (цель, бакет, retention и
    # ⚠️ enc_key, которым зашифрованы уже лежащие в хранилище conf-архивы) —
    # регенерация из файла ответов сделала бы их нерасшифровываемыми.
    if [[ -n "$(_conf_read_key backup target)" || -n "$(_conf_read_key backup bucket)" ]]; then
        preserved_backup="$(_conf_read_section backup)"
        log_info "Настроенная секция [backup] в cluster.conf сохраняется при перезаписи."
    fi
    mkdir -p "$(dirname "$target_conf")"
    cat > "$target_conf" <<EOF
# /etc/bitrix-cluster/cluster.conf
# Сгенерировано bcm install.sh
# $(date)

[meta]
app_version_source = runtime
benv_version_source = runtime
generated_by = bcm-install

[layer.lb]
nodes = $(IFS=,; echo "${LB_NODES[*]}")
EOF
    for name in "${LB_NODES[@]}"; do
        local ip="${LB_IPS[$name]}"
        local priority="100"
        local role="BACKUP"
        if [[ "$name" == "${LB_NODES[0]}" ]]; then
            priority="110"
            role="MASTER"
        fi
        cat >> "$target_conf" <<EOF
${name}.ip = ${ip}
${name}.priority = ${priority}
${name}.role = ${role}
EOF
    done

    cat >> "$target_conf" <<EOF

[layer.web]
nodes = $(IFS=,; echo "${WEB_NODES[*]}")
keepalived_vrid = ${WEB_VRID}
EOF
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        cat >> "$target_conf" <<EOF
${name}.ip = ${ip}
EOF
    done

    cat >> "$target_conf" <<EOF

[layer.pxc]
nodes = $(IFS=,; echo "${PXC_NODES[*]}")
writer = ${PXC_WRITER}
EOF
    for name in "${PXC_NODES[@]}"; do
        local ip="${PXC_IPS[$name]}"
        cat >> "$target_conf" <<EOF
${name}.ip = ${ip}
EOF
    done

    cat >> "$target_conf" <<EOF

[layer.s3]
nodes = $(IFS=,; echo "${S3_NODES[*]}")
port = ${S3_PORT}
EOF
    for name in "${S3_NODES[@]}"; do
        local ip="${S3_IPS[$name]}"
        cat >> "$target_conf" <<EOF
${name}.ip = ${ip}
EOF
    done

    cat >> "$target_conf" <<EOF

[network]
vip = ${VIP}
portal_domain = ${PORTAL_DOMAIN}

[cluster]
mode = normal
active_node = ${WEB_NODES[0]}

[lsyncd]
# Зеркало /upload между web-нодами (юнит lsyncd-upload, меню 6 → 10):
#   auto — держим, пока для /upload нет облачного хранилища (свой слой S3 или
#          внешний бакет в [s3_upload]);
#   on   — держим ВСЕГДА, в том числе вместе с облачным /upload: в бакет уходит
#          лишь то, что попало под FILE_RULES, а статика модулей, resize_cache и
#          файлы, залитые до подключения хранилища, остаются на дисках и обязаны
#          быть на ВСЕХ нодах (иначе round-robin отдаёт по ним 404);
#   off  — не держим.
# ⚠️ Зеркало включено ⇒ ОСНОВНОЙ lsyncd блок /upload не генерирует: одно дерево
# не должны толкать два инстанса (lsyncd_role.sh, меню 6 → 3).
upload_mirror = ${mirror_mode}

[session]
redis_vip = ${SESSION_VIP}
redis_port = ${SESSION_REDIS_PORT}
keepalived_vrid = ${SESSION_VRID}
maxmemory = ${SESSION_REDIS_MAXMEM}

[push]
redis_vip = ${PUSH_REDIS_VIP}
redis_port = ${PUSH_REDIS_PORT}
keepalived_vrid = ${PUSH_VRID}
maxmemory = ${PUSH_REDIS_MAXMEM}

[cache]
redis_vip = ${CACHE_REDIS_VIP}
redis_port = ${CACHE_REDIS_PORT}
keepalived_vrid = ${CACHE_VRID}
maxmemory = ${CACHE_REDIS_MAXMEM}

[proxysql]
port = ${PROXYSQL_PORT}
admin_port = ${PROXYSQL_ADMIN_PORT}
admin_user = ${PROXYSQL_ADMIN_USER}
admin_password = ${PROXYSQL_ADMIN_PASS}
monitor_user = ${PROXYSQL_MONITOR_USER}
monitor_password = ${PROXYSQL_MONITOR_PASS}
bitrix_db_user = ${BITRIX_DB_USER}
bitrix_db_password = ${BITRIX_DB_PASS}
hg_write = 10
hg_read = 20
hg_backup_write = 11
hg_offline = 30
# Разделение чтений (класс подключения BCM + пользователь-читатель ProxySQL); меню 4 → 8.
read_split = ${DB_READ_SPLIT}
reader_user = ${BITRIX_DB_USER}_ro

EOF

    # [s3_upload] и [backup] — только когда слой S3 развёрнут. Без него ни бакета
    # загрузок, ни цели для бэкапов не существует, а «мёртвые» параметры ввели бы
    # в заблуждение меню 11/13 и bcm_backup.sh.
    if s3_enabled; then
        cat >> "$target_conf" <<EOF
[s3_upload]
# Бакет MinIO для пользовательских файлов Bitrix (/upload). Регистрируется в
# модуле «Облачные хранилища» сидером BCM (меню 7 → Облачное хранилище /upload).
bucket = ${S3_UPLOAD_BUCKET}
endpoint = https://${VIP}:${S3_PORT}
region = us-east-1
access_key = ${S3_ACCESS_KEY:-minioadmin}
secret_key = ${S3_SECRET_KEY}
# ⚠️ MinIO работает по HTTPS (TLS терминирует САМ MinIO, см. configure_s3_tls) —
# обязательно для отдачи облачных файлов через серверный прокси Bitrix при https-портале
# (иначе ERR_HTTP2_PROTOCOL_ERROR на просмотре/скачивании). use_https=Y → бакет в модуле
# clouds регистрируется с USE_HTTPS=Y (сидер 11→3 читает это).
use_https = Y
# ⚠️ Модуль Bitrix clouds (CCloudStorageService_S3) использует ТОЛЬКО
# virtual-hosted-style (bucket.api_host) и подпись AWS V4 (region обязателен).
# В админке: «Имя сервера (API host)» = api_host (БЕЗ схемы), Регион = region, HTTPS = вкл.
# api_host резолвится на web-нодах в /etc/hosts на S3-VIP, MinIO MINIO_DOMAIN=vhost_domain.
# endpoint (с https://) — path-style для mc/бэкапов; серт доверен через CA (configure_s3_tls).
vhost_domain = ${S3_VHOST_DOMAIN}
api_host = ${S3_VHOST_DOMAIN}:${S3_PORT}

EOF
    elif [[ -n "$preserved_s3" ]]; then
        # Внешний бакет: своего слоя S3 нет, но хранилище для /upload есть —
        # секцию переносим как есть (её писал bcm_s3_external.sh после проверок).
        cat >> "$target_conf" <<EOF
${preserved_s3}

EOF
    else
        cat >> "$target_conf" <<EOF
# Слой S3 не развёрнут: секций [s3_upload] и [backup] нет. /upload лежит на дисках
# web-нод, бэкапы в S3 не настроены. Чтобы включить — добавьте 2+ S3-нод в файл
# ответов и повторите install.sh либо подключите внешний бакет провайдера
# (меню 11 → «Подключить внешнее S3-хранилище»).

EOF
    fi

    cat >> "$target_conf" <<EOF
[ssl]
# TLS терминируется на HAProxy (LB): один pem на оба LB в /etc/haproxy/certs/.
# mode: none | custom | letsencrypt (меняется меню 12). domain по умолчанию = домен портала.
mode = none
domain = ${PORTAL_DOMAIN}
le_email = ${LE_EMAIL}
force_https = ${FORCE_HTTPS}
acme_http_port = ${ACME_HTTP_PORT}
acme_ca = letsencrypt
# acme_method: http (HTTP-01 через acme_backend) | dns_cf (DNS-01 Cloudflare, токен из меню 12)
acme_method = http
# alt_names: дополнительные имена ТОГО ЖЕ сертификата Let's Encrypt (SAN), через запятую —
# другие адреса этого же портала. Задаются в меню 12 → 3; DNS каждого имени должен вести на VIP.
alt_names = ${preserved_alt_names}

EOF

    if [[ -n "$preserved_backup" ]]; then
        cat >> "$target_conf" <<EOF
${preserved_backup}

EOF
    elif s3_enabled; then
        cat >> "$target_conf" <<EOF
[backup]
# Куда складываем копии: target = s3 | nfs (пусто = s3, если развёрнут свой слой).
# Для s3 endpoint/ключи берутся из [s3_upload]; если бакет копий у ДРУГОГО
# провайдера или ключ скоуплен только на него — задайте здесь endpoint,
# access_key и secret_key, они перекрывают [s3_upload] (меню 13 их и пишет).
# enc_key — шифрование conf-архивов (внутри пароли/ключи); НЕ менять: старые
# архивы станет нечем расшифровать. retention применяет lifecycle бакета.
target = s3
bucket = ${BACKUP_BUCKET}
retention_days = ${BACKUP_RETENTION_DAYS}
enc_key = ${BACKUP_ENC_KEY}

EOF
    fi

    cat >> "$target_conf" <<EOF
[ssh]
private_key = /etc/bitrix-cluster/cluster_id_rsa
EOF
    chmod 600 "$target_conf"   # содержит пароли БД/ProxySQL/MinIO открытым текстом
    log_ok "Конфигурационный файл $target_conf успешно создан."
}

# ──── Настройка SSH-ключей ───────────────────────────────────────────────────
deploy_ssh_keys() {
    log_info "Настройка беспарольного SSH доступа..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] Генерация ключа и раскатка на узлы"
        return
    fi

    # Сгенерировать ключ
    bcm_generate_cluster_key >/dev/null

    local pubkey="${BCM_SSH_KEY}.pub"
    if [[ ! -f "$pubkey" ]]; then
        log_error "Не найден публичный ключ: $pubkey"
        exit 1
    fi

    local all_ips=()
    for ip in "${LB_IPS[@]}" "${WEB_IPS[@]}" "${PXC_IPS[@]}" "${S3_IPS[@]}"; do
        all_ips+=("$ip")
    done

    for ip in "${all_ips[@]}"; do
        if bcm_key_already_deployed "$ip"; then
            log_ok "SSH-ключ уже раскатан на $ip"
        else
            log_info "Копирование SSH-ключа на $ip..."
            if bcm_copy_key_to_node "$ip" "$ROOT_PASSWORD" "$pubkey"; then
                log_ok "SSH-ключ успешно раскатан на $ip"
            else
                log_error "Не удалось скопировать SSH-ключ на $ip. Проверьте пароль."
                exit 1
            fi
        fi
    done
}

# ──── Установка пакетов ──────────────────────────────────────────────────────
install_packages() {
    log_info "Установка пакетов на узлах кластера..."

    for name in "${PXC_NODES[@]}"; do
        local ip="${PXC_IPS[$name]}"
        log_info "Установка Percona XtraDB Cluster на $name ($ip)..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Установка PXC на $name"
        else
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y curl wget rsync || yum install -y curl wget rsync"
            
            # Проверяем и устанавливаем PXC
            if ! bcm_ssh_exec "$ip" "rpm -q percona-xtradb-cluster-server" | grep -q 'percona'; then
                bcm_ssh_exec_logged "$name" "$ip" "dnf install -y https://repo.percona.com/yum/percona-release-latest.noarch.rpm || yum install -y https://repo.percona.com/yum/percona-release-latest.noarch.rpm"
                # PXC 8.4 LTS (репо pxc-84-lts). ⚠️ В 8.4: mysql_native_password по
                # умолчанию выключен (включаем в pxc.cnf.tmpl — нужен ProxySQL),
                # expire_logs_days удалена (в шаблоне binlog_expire_logs_seconds).
                bcm_ssh_exec_logged "$name" "$ip" "percona-release enable pxc-84-lts release"
                bcm_ssh_exec_logged "$name" "$ip" "dnf install -y percona-xtradb-cluster-server || yum install -y percona-xtradb-cluster-server"
            else
                log_ok "  PXC уже установлен на $name"
            fi

            # Проверяем и устанавливаем Percona XtraBackup (необходим для SST)
            if ! bcm_ssh_exec "$ip" "rpm -q percona-xtrabackup-84" | grep -q 'xtrabackup'; then
                if ! bcm_ssh_exec "$ip" "rpm -q percona-release" | grep -q 'percona-release'; then
                    bcm_ssh_exec_logged "$name" "$ip" "dnf install -y https://repo.percona.com/yum/percona-release-latest.noarch.rpm || yum install -y https://repo.percona.com/yum/percona-release-latest.noarch.rpm"
                fi
                # PXB 8.4 (репо pxb-84-lts) — PXB 8.0 не умеет datadir PXC 8.4
                bcm_ssh_exec_logged "$name" "$ip" "percona-release enable pxb-84-lts release"
                bcm_ssh_exec_logged "$name" "$ip" "dnf install -y percona-xtrabackup-84 || yum install -y percona-xtrabackup-84"
            else
                log_ok "  XtraBackup уже установлен на $name"
            fi
        fi
    done

    # LB ноды
    for name in "${LB_NODES[@]}"; do
        local ip="${LB_IPS[$name]}"
        log_info "Установка HAProxy и Keepalived на $name ($ip)..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] ssh root@$ip 'dnf install -y haproxy keepalived'"
        else
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y haproxy keepalived || yum install -y haproxy keepalived"
            # socat нужен для управления HAProxy через admin-сокет (режим единой ноды)
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y curl wget rsync socat || yum install -y curl wget rsync socat"
        fi
    done

    # S3 ноды
    for name in "${S3_NODES[@]}"; do
        local ip="${S3_IPS[$name]}"
        log_info "Установка MinIO на $name ($ip)..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Установка MinIO на $name"
        else
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y curl wget rsync || yum install -y curl wget rsync"
            if bcm_ssh_exec "$ip" "[ -x /usr/local/bin/minio ] && echo 'exists'" | grep -q 'exists'; then
                log_ok "  MinIO уже установлен на $name"
            else
                bcm_ssh_exec_logged "$name" "$ip" "wget -qO /usr/local/bin/minio https://dl.min.io/server/minio/release/linux-amd64/minio"
                bcm_ssh_exec_logged "$name" "$ip" "chmod +x /usr/local/bin/minio"
                bcm_ssh_exec_logged "$name" "$ip" "wget -qO /usr/local/bin/mc https://dl.min.io/client/mc/release/linux-amd64/mc"
                bcm_ssh_exec_logged "$name" "$ip" "chmod +x /usr/local/bin/mc"
            fi
        fi
    done

    # WEB ноды
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        log_info "Установка bitrix-env, lsyncd и ProxySQL на $name ($ip)..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Установка пакетов web на $name"
        else
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y curl wget rsync || yum install -y curl wget rsync"

            # ⚠️ Признак «bitrix-env уже стоит» — НЕ только bitrix_menu.sh: этот файл кладёт
            # rpm-пакет bitrix-env в САМОМ НАЧАЛЕ работы bitrix-env-9.sh. Если вендорский
            # установщик оборвался позже (мы ловили обрыв на его `rpm -Uvh` и на требовании
            # перезагрузки из-за SELinux), маркер остаётся, а стека нет — повторный install.sh
            # тогда МОЛЧА пропускал установку, и падение всплывало через несколько шагов, на
            # копировании nginx-сниппета. Проверяем реально работающий набор: nginx + httpd.
            # ⚠️ Проверяем bx-nginx, а НЕ nginx: bitrix-env ставит СВОЮ сборку nginx
            # (пакет bx-nginx, юнит тот же nginx.service). `rpm -q nginx` на нормально
            # установленной ноде отвечает «not installed» — с ним условие никогда не
            # выполнялось бы и вендорский установщик перезапускался бы на каждом прогоне.
            if bcm_ssh_exec "$ip" "[ -f /opt/webdir/bin/bitrix_menu.sh ] && rpm -q bx-nginx >/dev/null 2>&1 && rpm -q httpd >/dev/null 2>&1 && echo 'installed'" | grep -q 'installed'; then
                log_ok "  bitrix-env уже установлен на $name"
            else
                # ⚠️ PHP на web-нодах приходит ТОЛЬКО из remi (так устроен bitrix-env), но в
                # ol9_appstream лежат php-pecl-* под системный PHP 8.0 с БОЛЬШИМ release
                # (напр. php-pecl-rrd-2.0.3-3.el9 против remi-шного -2.el9.remi.8.2). Полный
                # `dnf update`, который делает bitrix-env-9.sh, считает их кандидатами на
                # обновление и упирается в «cannot install both php-common-8.0…and 8.2…»,
                # после чего печатает «Error updating the system» и выходит. Исключаем php-*
                # из appstream — remi остаётся единственным источником PHP.
                bcm_ssh_exec_logged "$name" "$ip" "dnf config-manager --save '--setopt=ol9_appstream.excludepkgs=php-*' >/dev/null 2>&1 || true; true"

                # ⚠️ bitrix-env-9.sh в конце ставит свои сборки одной командой
                # `rpm -Uvh mariadb-connector-c perl-DBD-MySQL`. Если ЛЮБОЙ из них той же
                # версии уже стоит (остался от прерванного прогона или пришёл зависимостью),
                # rpm отвечает «already installed», возвращает ненулевой код, и вендорский
                # установщик падает с «rpm error» — уже ПОСЛЕ того, как поставил весь стек.
                # Снимаем оба заранее: они не тянут за собой зависимостей и возвращаются
                # через секунды из набора bitrix-env. Ветка выполняется только когда стек
                # ещё не установлен, поэтому рабочей ноде удаление не грозит.
                bcm_ssh_exec_logged "$name" "$ip" "rpm -e --nodeps mariadb-connector-c perl-DBD-MySQL >/dev/null 2>&1; true"

                log_info "  Скачивание и запуск bitrix-env-9.sh на $name (это займет некоторое время)..."
                bcm_ssh_exec_logged "$name" "$ip" "wget -qO /tmp/bitrix-env-9.sh https://repos.1c-bitrix.ru/dnf/bitrix-env-9.sh || wget -qO /tmp/bitrix-env-9.sh https://repo.bitrix.info/dnf/bitrix-env-9.sh"
                bcm_ssh_exec_logged "$name" "$ip" "chmod +x /tmp/bitrix-env-9.sh"
                bcm_ssh_exec_logged "$name" "$ip" "bash /tmp/bitrix-env-9.sh -s -p"
            fi

            # Репозиторий ProxySQL
            bcm_ssh_exec_logged "$name" "$ip" "cat <<'EOF' > /etc/yum.repos.d/proxysql.repo
[proxysql]
name=ProxySQL YUM repository
baseurl=https://repo.proxysql.com/ProxySQL/proxysql-2.6.x/centos/\$releasever/
gpgcheck=1
gpgkey=https://repo.proxysql.com/ProxySQL/repo_pub_key
enabled=1
EOF"
            # ⚠️ lsyncd есть ТОЛЬКО в EPEL: в базовых репозиториях RHEL/Oracle Linux 9
            # (baseos/appstream/UEK) его нет — «No matching Packages», и установка пакетов
            # web-ноды падала бы целиком (проверено вживую на Oracle Linux 9.8). Имя пакета
            # репозитория различается: Oracle Linux — oracle-epel-release-el9 (подключает
            # ol9_developer_EPEL), RHEL/Alma/Rocky — epel-release; последний фолбэк — rpm с
            # dl.fedoraproject.org. Идемпотентно: если EPEL уже есть, шаг ничего не делает.
            bcm_ssh_exec_logged "$name" "$ip" "rpm -q oracle-epel-release-el9 >/dev/null 2>&1 || rpm -q epel-release >/dev/null 2>&1 || dnf install -y oracle-epel-release-el9 || dnf install -y epel-release || dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm"
            bcm_ssh_exec_logged "$name" "$ip" "dnf install -y proxysql lsyncd keepalived || yum install -y proxysql lsyncd keepalived"
        fi
    done
}

# ──── Полный список unicast-пиров для блока unicast_peer { __PEER_IP__ } ──────
# ⚠️⚠️ Возвращает IP ВСЕХ узлов слоя, КРОМЕ self, как многострочный список (для
# render_multiline; отступ 8 пробелов под блок unicast_peer). РАНЕЕ peer строился как
# «первый отличный от self узел + break» — для 2 нод ок, но при 3+ нодах каждая нода
# знала лишь ОДНОГО пира → неполный меш → VRRP не доходит до части нод → они уходят в
# MASTER → split-brain (ловили вживую на web03: дубликат redis-VIP на web01 и web03).
# Аргументы: $1=self, далее пары name:ip.
_bcm_peers_ml() {
    local self="$1"; shift
    local out="" pair pn pip
    for pair in "$@"; do
        pn="${pair%%:*}"; pip="${pair#*:}"
        [[ "$pn" == "$self" ]] && continue
        if [[ -z "$out" ]]; then out="$pip"; else out="${out}\n        ${pip}"; fi
    done
    printf '%s' "$out"
}

# ──── Настройка фаервола на узлах ─────────────────────────────────────────────
configure_firewall_for_node() {
    local node_name="$1"
    local ip="$2"
    local role="$3"

    if bcm_ssh_exec "$ip" "systemctl is-active firewalld &>/dev/null"; then
        log_info "Настройка firewalld на $node_name ($ip)..."
        case "$role" in
            lb)
                # 8402 — ответчик ACME HTTP-01 (acme.sh --standalone): на него ходит
                # HAProxy соседнего LB; наружу отдаёт только challenge-токены (безвредно).
                # 9000 (S3-фронт) — только если слой S3 развёрнут: он опционален.
                local lb_s3_port=""
                s3_enabled && lb_s3_port="firewall-cmd --permanent --add-port=9000/tcp; "
                bcm_ssh_exec_logged "$node_name" "$ip" "firewall-cmd --permanent --add-service=http; firewall-cmd --permanent --add-service=https; ${lb_s3_port}firewall-cmd --permanent --add-port=6033/tcp; firewall-cmd --permanent --add-port=${ACME_HTTP_PORT}/tcp; firewall-cmd --permanent --add-protocol=vrrp; firewall-cmd --reload"
                ;;
            web)
                # ⚠️⚠️ HTTP/HTTPS web-ноды НЕ открываем всему миру: портал обязан
                # приходить через LB. Прямое обращение по IP ноды обходит HAProxy и
                # ломает инварианты кластера — нет sticky-cookie BXSRV (многошаговый
                # загрузчик Диска/CRM рвётся), нет закрепления /bitrix/admin на
                # источнике lsyncd (правки уедут на не-источник и будут затёрты
                # синхронизацией), нет принудительного HTTPS. Плюс ноды с публичным
                # IP непрерывно сканируются ботами (ловили вживую: запросы /.env.bak
                # прямо по IP web-нод, мимо балансировщика).
                # Разрешаем 80/443 ТОЛЬКО с LB (трафик портала + health-check'и) и с
                # соседних web (Transformer: workerd качает исходники по http через
                # TRANSFORMER_VIP, который живёт на web-ноде). Локальные self-check'и
                # Bitrix идут на 127.0.0.1 (домен портала в /etc/hosts) — loopback
                # фаерволом не фильтруется.
                # ⚠️ Снимаем и service http/https (их добавлял BCM), и порты 80/443
                # (их добавляет установщик bitrix-env) — иначе ограничение не вступит
                # в силу. Шаг идемпотентен: повторный прогон install.sh вернёт правила,
                # если ansible bitrix-env снова откроет порты.
                local fw_web_allow="" src
                for src in "${LB_NODES[@]}"; do
                    fw_web_allow="${fw_web_allow}firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=${LB_IPS[$src]}/32 port port=80 protocol=tcp accept'; "
                    fw_web_allow="${fw_web_allow}firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=${LB_IPS[$src]}/32 port port=443 protocol=tcp accept'; "
                done
                for src in "${WEB_NODES[@]}"; do
                    [[ "$src" == "$node_name" ]] && continue
                    fw_web_allow="${fw_web_allow}firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=${WEB_IPS[$src]}/32 port port=80 protocol=tcp accept'; "
                    fw_web_allow="${fw_web_allow}firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=${WEB_IPS[$src]}/32 port port=443 protocol=tcp accept'; "
                done
                bcm_ssh_exec_logged "$node_name" "$ip" "firewall-cmd --permanent --remove-service=http 2>/dev/null; firewall-cmd --permanent --remove-service=https 2>/dev/null; firewall-cmd --permanent --remove-port=80/tcp 2>/dev/null; firewall-cmd --permanent --remove-port=443/tcp 2>/dev/null; ${fw_web_allow}firewall-cmd --permanent --add-port=6032-6033/tcp; firewall-cmd --permanent --add-port=8010-8015/tcp; firewall-cmd --permanent --add-protocol=vrrp; firewall-cmd --reload"
                ;;
            pxc)
                # ⚠️⚠️ НЕ service mysql и НЕ порты Galera «всем»: так было, и на кластере с
                # публичными адресами 3306 и 4567 оказались доступны из интернета
                # (ловили вживую, сентябрь 2026) — от базы отделял один пароль bitrix@%.
                # 3306 — только с web-нод (ProxySQL) и PXC-пиров; 4567/4568/4444 —
                # только с PXC-пиров. Исполнитель снимает и широкие правила прежних
                # прогонов (идемпотентно, разрешения ставятся до снятия).
                local pxc_ip_list="" web_ip_list="" n
                for n in "${PXC_NODES[@]}"; do pxc_ip_list+="${PXC_IPS[$n]} "; done
                for n in "${WEB_NODES[@]}"; do web_ip_list+="${WEB_IPS[$n]} "; done
                bcm_pxch_firewall_node "$ip" "$pxc_ip_list" "$web_ip_list" \
                    || log_warn "  $node_name: firewall PXC настроить не удалось — проверьте firewalld."
                ;;
            s3)
                bcm_ssh_exec_logged "$node_name" "$ip" "firewall-cmd --permanent --add-port=9000/tcp; firewall-cmd --permanent --add-port=9001/tcp; firewall-cmd --reload"
                ;;
        esac
    fi
}

# ──── Подготовка выделенного диска под хранилище MinIO (опционально) ─────────
# Если для S3-ноды задано блочное устройство (S3_DATA_DISKS_LIST или общий S3_DATA_DISK),
# форматирует его (по умолчанию xfs — рекомендация MinIO) и монтирует в S3_DATA_MOUNT,
# чтобы данные MinIO жили на отдельном диске, а не на корневой ФС.
# ⚠️ Форматирование УНИЧТОЖАЕТ данные на устройстве: пропускается, если на нём уже есть
# ФС (кроме S3_DATA_DISK_FORCE=1). Идемпотентно: запись в /etc/fstab по UUID.
# Если устройство не задано — возвращает 0 (данные на корневой ФС, как раньше).
# ──── TLS для S3 (MinIO) ─────────────────────────────────────────────────────
# ⚠️⚠️ MinIO ОБЯЗАН отвечать по HTTPS. Причина (диагностировано вживую, июнь 2026):
# при https-портале Bitrix формирует URL облачного файла со схемой https:// (ИГНОРИРУЯ
# USE_HTTPS бакета — берёт схему текущего запроса), а disk.api.file.download — серверный
# прокси: PHP сам качает объект из S3 и стримит клиенту, заранее выставив Content-Length.
# Если MinIO слушает только http (а :9000 был mode tcp без TLS), фетч https://…:9000 падает
# на TLS-handshake → тело пустое при заявленной длине → HAProxy рвёт H2-поток → браузерный
# ERR_HTTP2_PROTOCOL_ERROR на просмотре/скачивании ЛЮБОГО облачного файла. Фикс: TLS
# терминирует САМ MinIO (S3-фронт HAProxy остаётся mode tcp passthrough — подпись AWS v4
# цела end-to-end, mc/бэкапы/site-replication не ломаются). Свой CA + серт (SAN: vhost-домен,
# *.vhost, IP всех S3-нод и VIP, localhost); CA — в доверенные на web+s3 (mc/php/curl
# верифицируют без --insecure). Идемпотентно: CA/серт создаются один раз и переиспользуются.
_bcm_s3_tls_dir="/etc/bitrix-cluster/s3-tls"
configure_s3_tls() {
    s3_enabled || return 0
    [[ "$DRY_RUN" -eq 1 ]] && { log_info "[DRY RUN] Генерация серта S3 (MinIO TLS)"; return 0; }
    command -v openssl >/dev/null 2>&1 || { log_error "Нужен openssl для генерации серта S3 (MinIO TLS)."; exit 1; }
    local d="$_bcm_s3_tls_dir"
    mkdir -p "$d"; chmod 700 "$d"
    if [[ -f "$d/public.crt" && -f "$d/private.key" && -f "$d/ca.crt" ]]; then
        log_info "Серт S3 TLS уже существует — переиспользую (${d})."
        return 0
    fi
    log_info "Генерация внутреннего CA и серта S3 (MinIO TLS)..."
    # SAN: vhost-домен + wildcard + localhost + VIP + IP всех S3-нод.
    local alt="" i=1 j=1 n nip
    alt+="DNS.${j}=${S3_VHOST_DOMAIN}\n"; ((j++))
    alt+="DNS.${j}=*.${S3_VHOST_DOMAIN}\n"; ((j++))
    alt+="DNS.${j}=localhost\n"
    alt+="IP.${i}=${VIP}\n"; ((i++))
    alt+="IP.${i}=127.0.0.1\n"; ((i++))
    for n in "${S3_NODES[@]}"; do nip="${S3_IPS[$n]}"; alt+="IP.${i}=${nip}\n"; ((i++)); done
    {
        printf '[req]\ndistinguished_name=dn\nreq_extensions=v3\nprompt=no\n'
        printf '[dn]\nO=BCM Cluster\nCN=%s\n[v3]\nsubjectAltName=@alt\n[alt]\n' "$S3_VHOST_DOMAIN"
        printf '%b' "$alt"
    } > "$d/san.cnf"
    openssl genrsa -out "$d/ca.key" 4096 2>/dev/null
    openssl req -x509 -new -nodes -key "$d/ca.key" -sha256 -days 3650 \
        -out "$d/ca.crt" -subj "/O=BCM Cluster/CN=BCM S3 Internal CA" 2>/dev/null
    openssl genrsa -out "$d/private.key" 2048 2>/dev/null
    openssl req -new -key "$d/private.key" -out "$d/s3.csr" -config "$d/san.cnf" 2>/dev/null
    openssl x509 -req -in "$d/s3.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial \
        -out "$d/s3.crt" -days 1825 -sha256 -extensions v3 -extfile "$d/san.cnf" 2>/dev/null
    cat "$d/s3.crt" "$d/ca.crt" > "$d/public.crt"
    chmod 600 "$d/private.key" "$d/ca.key"
    log_ok "  Серт S3 сгенерирован (SAN: ${S3_VHOST_DOMAIN}, *.${S3_VHOST_DOMAIN}, VIP, S3-IP)."
}

# Раскатать доверенный CA серта S3 на ноду (web/s3) — чтобы mc/php-curl верифицировали
# https://<S3-VIP>:9000 без --insecure. Идемпотентно (фикс. имя в anchors).
_bcm_install_s3_ca() {
    local ip="$1"
    [[ -f "${_bcm_s3_tls_dir}/ca.crt" ]] || return 0
    bcm_ssh_copy_file "${_bcm_s3_tls_dir}/ca.crt" "$ip" "/etc/pki/ca-trust/source/anchors/bcm-s3-ca.crt"
    bcm_ssh_exec "$ip" "command -v update-ca-trust >/dev/null 2>&1 && update-ca-trust extract || true"
}

# Положить серт MinIO в certs-dir ноды (MinIO авто-включает TLS при наличии
# /root/.minio/certs/{public.crt,private.key}). Вызывать ДО старта minio.
_bcm_deploy_s3_cert() {
    local ip="$1"
    bcm_ssh_exec "$ip" "mkdir -p /root/.minio/certs"
    bcm_ssh_copy_file "${_bcm_s3_tls_dir}/public.crt"  "$ip" "/root/.minio/certs/public.crt"
    bcm_ssh_copy_file "${_bcm_s3_tls_dir}/private.key" "$ip" "/root/.minio/certs/private.key"
    bcm_ssh_exec "$ip" "chmod 600 /root/.minio/certs/private.key && chmod 644 /root/.minio/certs/public.crt"
}

prepare_s3_data_disk() {
    local name="$1" ip="$2"
    local dev="${S3_DATA_DISKS[$name]:-$S3_DATA_DISK}"
    [[ -z "$dev" ]] && return 0   # выделенный диск не задан — используем корневую ФС

    local mount="${S3_DATA_MOUNT:-/var/lib/minio}"
    local fs="${S3_DATA_FS:-xfs}"
    local force="${S3_DATA_DISK_FORCE:-0}"

    log_info "Подготовка выделенного диска $dev под MinIO на $name (монтирование в $mount)..."

    # Скрипт выполняется на ноде: проверка устройства, формат при необходимости, fstab+mount.
    # Install-side значения подставляются heredoc'ом, remote-переменные экранированы (\$).
    local script
    script=$(cat <<REMOTE
set -euo pipefail
dev="$dev"; mount="$mount"; fs="$fs"; force="$force"

if [ ! -b "\$dev" ]; then
    echo "BCM_ERR: устройство \$dev не найдено или не является блочным" >&2
    exit 10
fi

# Уже смонтировано в целевую точку → ничего не делаем (идемпотентность).
if findmnt -rno TARGET "\$dev" 2>/dev/null | grep -qx "\$mount"; then
    echo "уже смонтировано: \$dev -> \$mount"
else
    existing_fs="\$(blkid -o value -s TYPE "\$dev" 2>/dev/null || true)"
    if [ -n "\$existing_fs" ] && [ "\$force" != "1" ]; then
        echo "на \$dev уже есть ФС (\$existing_fs) — форматирование пропущено, монтируем как есть"
    else
        echo "форматирование \$dev в \$fs..."
        case "\$fs" in
            xfs)  mkfs.xfs -f "\$dev" ;;
            ext4) mkfs.ext4 -F "\$dev" ;;
            *)    echo "BCM_ERR: неподдерживаемая ФС '\$fs' (xfs|ext4)" >&2; exit 11 ;;
        esac
    fi
    mkdir -p "\$mount"
    uuid="\$(blkid -o value -s UUID "\$dev")"
    [ -n "\$uuid" ] || { echo "BCM_ERR: не удалось получить UUID \$dev" >&2; exit 12; }
    # Монтирование по UUID (устойчиво к перенумерации устройств при перезагрузке).
    if ! grep -q "UUID=\$uuid[[:space:]]" /etc/fstab; then
        echo "UUID=\$uuid \$mount \$fs defaults,noatime 0 2" >> /etc/fstab
    fi
    mountpoint -q "\$mount" || mount "\$mount"
fi
echo "MinIO data dir: \$mount/data (диск \$dev)"
REMOTE
)
    if ! bcm_ssh_exec_logged "$name" "$ip" "$script"; then
        log_error "Не удалось подготовить диск $dev на $name (см. лог ноды). Установка прервана."
        exit 1
    fi
}

# ──── Конфигурация сервисов ──────────────────────────────────────────────────
configure_services() {
    log_info "Конфигурация сервисов на узлах..."

    # 1. PXC Настройка

    local galera_nodes=""
    for name in "${PXC_NODES[@]}"; do
        galera_nodes="${galera_nodes}${PXC_IPS[$name]},"
    done
    galera_nodes="${galera_nodes%,}"

    # Таймзона БД = таймзона web-нод (требование Bitrix «время БД == время web»).
    local db_tz; db_tz=$(_bcm_web_timezone)
    log_info "Таймзона БД будет выставлена под web-ноды: ${db_tz}"

    local server_id=1
    for name in "${PXC_NODES[@]}"; do
        local ip="${PXC_IPS[$name]}"
        log_info "Настройка PXC на $name ($ip)..."

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Настройка PXC $name"
            ((server_id++))
            continue
        fi

        configure_firewall_for_node "$name" "$ip" "pxc"

        local local_pxc_cfg="/tmp/pxc.cnf"
        cp "${BCM_BASE_DIR}/templates/pxc.cnf.tmpl" "$local_pxc_cfg"

        sed -i "s/__SERVER_ID__/${server_id}/g" "$local_pxc_cfg"
        sed -i "s/__NODE_NAME__/${name}/g" "$local_pxc_cfg"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_pxc_cfg"
        sed -i "s/__CLUSTER_NAME__/bitrix_pxc/g" "$local_pxc_cfg"
        sed -i "s/__GALERA_NODES_LIST__/${galera_nodes}/g" "$local_pxc_cfg"
        # innodb_buffer_pool_size — авто-подбор от RAM ноды. Замерено на PXC 8.4 (crm-кластер,
        # 15,5 ГБ RAM): mysqld держит сверх пула ~2,3 ГБ (gcache, соединения, словарь, TLS,
        # performance_schema), ОС и страничному кэшу нужен ещё ~1 ГБ. Прежние 75 % RAM под пул
        # давали RSS 13,4 из 15,5 ГБ, swap и алерты «память >90 %» на всех трёх узлах.
        # → pool = 0.65*RAM − 512M, округлённый ВНИЗ до кратного 1024M: сервер сам округляет
        # пул ВВЕРХ до instances(8, drop-in) × chunk(128M) = 1 ГБ, и 10524M превращались в 11 ГБ.
        # Floor 1024M; fallback 1024M. На 15,5 ГБ → 9 ГБ (RSS ~11,4 ГБ, свободно ~27 %).
        local node_mem_mb pool_mb
        node_mem_mb=$(bcm_ssh_exec "$ip" "awk '/MemTotal/{print int(\$2/1024)}' /proc/meminfo" 2>/dev/null | tr -d '[:space:]') || true
        if [[ "$node_mem_mb" =~ ^[0-9]+$ && "$node_mem_mb" -ge 2048 ]]; then
            pool_mb=$(( node_mem_mb * 65 / 100 - 512 ))
            pool_mb=$(( pool_mb / 1024 * 1024 ))
            [[ "$pool_mb" -lt 1024 ]] && pool_mb=1024
        else
            pool_mb=1024
            log_warn "  Не удалось определить RAM ноды $name — innodb_buffer_pool_size=1024M (fallback)."
        fi
        log_info "  innodb_buffer_pool_size на $name: ${pool_mb}M (RAM: ${node_mem_mb:-?}M)"
        sed -i "s/__INNODB_BUFFER_SIZE__/${pool_mb}M/g" "$local_pxc_cfg"
        # Причинная согласованность чтений нужна только при разделении чтений.
        sed -i "s/__WSREP_SYNC_WAIT__/$( [[ "$DB_READ_SPLIT" == "1" ]] && echo 1 || echo 0 )/g" "$local_pxc_cfg"
        render_value "$local_pxc_cfg" "__DB_TIMEZONE__" "$db_tz"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/mysql/conf.d /etc/mysql/mysql.conf.d /var/log/mysql"
        bcm_ssh_exec_logged "$name" "$ip" "chown -R mysql:mysql /var/log/mysql || true"
        bcm_ssh_copy_file "$local_pxc_cfg" "$ip" "/etc/my.cnf"
        # Инициализация datadir без пароля root, если он еще не инициализирован
        bcm_ssh_exec_logged "$name" "$ip" "[ ! -d /var/lib/mysql/mysql ] && mysqld --initialize-insecure --datadir=/var/lib/mysql --user=mysql || true"

        rm -f "$local_pxc_cfg"
        ((server_id++))
    done

    # Бутстрап базы данных
    if [[ "$DRY_RUN" -eq 0 ]]; then
        local writer_ip="${PXC_IPS[$PXC_WRITER]}"

        # Идемпотентность: не трогаем уже работающий первичный компонент кластера.
        # Принудительный bootstrap здорового узла мог бы привести к split-brain.
        if pxc_is_primary "$writer_ip"; then
            log_ok "Узел-writer $PXC_WRITER уже работает как Primary — бутстрап пропущен."
            bcm_ssh_exec_logged "$PXC_WRITER" "$writer_ip" "systemctl enable mysql"
        else
            log_info "Бутстрап первого PXC узла (writer: $PXC_WRITER, IP: $writer_ip)..."
            bcm_ssh_exec_logged "$PXC_WRITER" "$writer_ip" "systemctl stop mysqld 2>/dev/null || systemctl stop mysql 2>/dev/null || true"
            # safe_to_bootstrap: 1 нужен только при первичной инициализации/повторном
            # запуске на уже остановленном узле. Выполняется только когда узел НЕ Primary.
            bcm_ssh_exec_logged "$PXC_WRITER" "$writer_ip" "[ -f /var/lib/mysql/grastate.dat ] && sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat || true"
            bcm_ssh_exec_logged "$PXC_WRITER" "$writer_ip" "systemctl start mysql@bootstrap"
            bcm_ssh_exec_logged "$PXC_WRITER" "$writer_ip" "systemctl enable mysql"

            log_info "Ожидание готовности writer-узла (Synced)..."
            if ! pxc_wait_synced "$writer_ip" 180; then
                log_error "Узел-writer $PXC_WRITER не вошёл в состояние Synced за отведённое время."
                log_error "Проверьте журнал MySQL на $writer_ip перед повторным запуском."
                exit 1
            fi
            log_ok "Writer-узел $PXC_WRITER синхронизирован."
        fi

        # Создание служебных пользователей (идемпотентно).
        # SQL передаётся в mysql через stdin: пароли не попадают ни в список процессов
        # (ps), ни в логи нод (используем bcm_ssh_exec без логирования команды).
        # ВАЖНО: mysql_native_password обязателен — PXC 8 по умолчанию caching_sha2,
        # а ProxySQL ходит на backend по native; иначе ProxySQL не подключится к PXC.
        # Пользователь-читатель разделения чтений: тот же пароль, что у основного,
        # но только SELECT — через него класс подключения BCM шлёт чистые SELECT на
        # реплики (ProxySQL default_hostgroup=HG_READ). Ничего, кроме чтения, он не может.
        # ⚠️ host учёток — маска подсети кластера («a.b.c.%»), не '%': от «откуда
        # угодно» с ALL PRIVILEGES отделял бы один пароль. Все ноды в одной /24 —
        # иначе маска вырождается в '%' с предупреждением (см. bcm_pxc_harden.sh).
        # Повторный прогон на старом кластере: широкие учётки сперва ПЕРЕНОСИМ
        # (RENAME USER — пароль/гранты целы), иначе CREATE завёл бы вторую копию.
        local db_host
        db_host="$(bcm_pxch_host_pattern "${LB_IPS[@]}" "${WEB_IPS[@]}" "${PXC_IPS[@]}" "${S3_IPS[@]}")"
        [[ "$db_host" == "%" ]] && log_warn "Ноды кластера в разных подсетях — учётки БД получают host='%'."
        bcm_pxch_scope_users "$writer_ip" "$db_host" "${PROXYSQL_MONITOR_USER} ${BITRIX_DB_USER} ${BITRIX_DB_USER}_ro" \
            || log_warn "Перенос учёток на маску ${db_host} прошёл не полностью — см. выше."
        local ro_user_sql=""
        if [[ "$DB_READ_SPLIT" == "1" ]]; then
            ro_user_sql="CREATE USER IF NOT EXISTS '${BITRIX_DB_USER}_ro'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${BITRIX_DB_PASS}';
ALTER USER '${BITRIX_DB_USER}_ro'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${BITRIX_DB_PASS}';
GRANT SELECT ON *.* TO '${BITRIX_DB_USER}_ro'@'${db_host}';"
        fi
        log_info "Создание пользователей monitor/${BITRIX_DB_USER}$( [[ "$DB_READ_SPLIT" == "1" ]] && echo "/${BITRIX_DB_USER}_ro" )@${db_host} на $PXC_WRITER (native auth)..."
        bcm_ssh_exec "$writer_ip" "mysql" <<SQL || log_warn "Не удалось создать пользователей БД (см. состояние кластера)."
CREATE USER IF NOT EXISTS '${PROXYSQL_MONITOR_USER}'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${PROXYSQL_MONITOR_PASS}';
ALTER USER '${PROXYSQL_MONITOR_USER}'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${PROXYSQL_MONITOR_PASS}';
GRANT USAGE, REPLICATION CLIENT ON *.* TO '${PROXYSQL_MONITOR_USER}'@'${db_host}';
CREATE USER IF NOT EXISTS '${BITRIX_DB_USER}'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${BITRIX_DB_PASS}';
ALTER USER '${BITRIX_DB_USER}'@'${db_host}' IDENTIFIED WITH mysql_native_password BY '${BITRIX_DB_PASS}';
GRANT ALL PRIVILEGES ON *.* TO '${BITRIX_DB_USER}'@'${db_host}';
${ro_user_sql}
FLUSH PRIVILEGES;
SQL

        # Запуск остальных PXC узлов
        # Сначала скопируем SSL-сертификаты с бутстрап-узла на остальные, чтобы Galera SSL соединение работало
        local temp_ssl_dir="/tmp/bcm-ssl-temp"
        mkdir -p "$temp_ssl_dir"
        for f in ca.pem ca-key.pem server-cert.pem server-key.pem client-cert.pem client-key.pem; do
            bcm_ssh_fetch_file "$writer_ip" "/var/lib/mysql/$f" "${temp_ssl_dir}/$f" || true
        done

        for name in "${PXC_NODES[@]}"; do
            [[ "$name" == "$PXC_WRITER" ]] && continue
            local ip="${PXC_IPS[$name]}"

            # Узел уже в кластере — не перезапускаем без необходимости
            if pxc_is_primary "$ip"; then
                log_ok "Узел $name ($ip) уже в кластере (Primary) — пропускаем присоединение."
                bcm_ssh_exec_logged "$name" "$ip" "systemctl enable mysql"
                continue
            fi

            # Копируем сертификаты на присоединяемый узел
            for f in ca.pem ca-key.pem server-cert.pem server-key.pem client-cert.pem client-key.pem; do
                if [[ -f "${temp_ssl_dir}/$f" ]]; then
                    bcm_ssh_copy_file "${temp_ssl_dir}/$f" "$ip" "/var/lib/mysql/$f"
                    bcm_ssh_exec "$ip" "chown mysql:mysql /var/lib/mysql/$f && chmod 640 /var/lib/mysql/$f"
                fi
            done

            log_info "Присоединение $name ($ip) к PXC кластеру (выполняется SST, может занять время)..."
            bcm_ssh_exec_logged "$name" "$ip" "systemctl stop mysqld 2>/dev/null || systemctl stop mysql 2>/dev/null || true"
            bcm_ssh_exec_logged "$name" "$ip" "systemctl enable mysql && systemctl restart mysql"

            # Дожидаемся фактического вхождения в кластер, прежде чем идти дальше
            if pxc_wait_synced "$ip" 600; then
                log_ok "Узел $name ($ip) синхронизирован с кластером."
            else
                log_warn "Узел $name ($ip) не достиг состояния Synced за 10 минут. Проверьте журнал MySQL/SST."
            fi
        done
        rm -rf "$temp_ssl_dir"

        # root@localhost → auth_socket. ТОЛЬКО когда все ноды уже в кластере: сперва
        # плагин на каждой (INSTALL PLUGIN не реплицируется), потом ALTER USER на
        # writer (реплицируется TOI). Пустой пароль root'а — это «любой shell на
        # ноде = root базы»; auth_socket оставляет доступ root'у ОС и никому больше.
        if [[ "$DRY_RUN" -eq 0 ]]; then
            local pxc_ip_list="" n
            for n in "${PXC_NODES[@]}"; do pxc_ip_list+="${PXC_IPS[$n]} "; done
            log_info "root@localhost → auth_socket на PXC..."
            bcm_pxch_root_socket "$pxc_ip_list" "$writer_ip" \
                || log_warn "auth_socket для root не применён — root@localhost остаётся с пустым паролем (меню 3 → 11)."
        fi
    fi

    # 2. HAProxy конфигурация
    local stats_pass
    stats_pass=$(_bcm_rand_hex 8)
    local local_haproxy_cfg="/tmp/haproxy.cfg"
    cp "${BCM_BASE_DIR}/templates/haproxy.cfg.tmpl" "$local_haproxy_cfg"
    render_value "$local_haproxy_cfg" "__BCM_STATS_PASSWORD__" "$stats_pass"
    render_value "$local_haproxy_cfg" "__STATS_PORT__" "$HAPROXY_STATS_PORT"

    # web_backend — со sticky-cookie (server-line `cookie <name>` + директива
    # `cookie ... insert` в стансе): многошаговый протокол загрузчика Bitrix
    # (BX:Main:Uploader) держит состояние догрузки node-local → без аффинности
    # round-robin рвёт finalize/resume («Could not resume file transfer», дубли-
    # сироты в S3, нет Disk-объекта). Bitrix-кластер требует sticky. web_cache_backend
    # — БЕЗ cookie, у него своя схема (см. ниже). Аналогично admin (balance first →
    # всегда primary).
    local web_backends="" web_backends_sticky=""
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        web_backends="${web_backends}    server ${name} ${ip}:80 check inter 2s fall 3 rise 2\n"
        web_backends_sticky="${web_backends_sticky}    server ${name} ${ip}:80 cookie ${name} check inter 2s fall 3 rise 2\n"
    done
    render_multiline "$local_haproxy_cfg" "__BCM_WEB_NODES_BACKENDS__" "$web_backends_sticky"

    # ⚠️ web_cache_backend (CSS/JS-кэш) — трафик закреплён за первой web-нодой
    # (источник lsyncd и admin-primary) через `balance first`. Закрепление нужно,
    # потому что часть бандлов имеет фиксированное имя без контент-хэша
    # (kernel_*_v1.js): нода собирает его лениво как снимок своего состояния, и
    # после обновления модулей под одним именем на нодах лежат РАЗНЫЕ файлы.
    # Round-robin отдавал бы браузеру то один, то другой (обе ноды — 200) → часть
    # компонентов не инициализируется, портал рисуется без стилей.
    #
    # ⚠️⚠️ Пиры при этом ОБЫЧНЫЕ серверы, БЕЗ `backup` (ловили вживую, август 2026):
    # `backup` задействуется, только когда все активные ноды DOWN, поэтому
    # redispatch по `retry-on 404` не мог до них дотянуться. А 404 здесь — штатная
    # ситуация: бандл собирает та нода, что отрисовала страницу, и если пользователь
    # закреплён sticky-cookie за другой, у первой ноды его просто нет. Получался
    # вечный 404 при живой ноде — портал без стилей до ручной синхронизации
    # /bitrix/cache. С активными пирами повтор уходит к соседу и берёт готовый файл.
    local cache_src="${WEB_NODES[0]}"
    local web_cache_backends=""
    web_cache_backends="${web_cache_backends}    server ${cache_src} ${WEB_IPS[$cache_src]}:80 check inter 2s fall 3 rise 2\n"
    for name in "${WEB_NODES[@]}"; do
        [[ "$name" == "$cache_src" ]] && continue
        web_cache_backends="${web_cache_backends}    server ${name} ${WEB_IPS[$name]}:80 check inter 2s fall 3 rise 2\n"
    done
    render_multiline "$local_haproxy_cfg" "__BCM_WEB_CACHE_BACKENDS__" "$web_cache_backends"

    # Admin/запись (/bitrix/admin) — только на источник lsyncd (первый web),
    # остальные ноды как backup (берутся лишь при падении источника). Так
    # обновления модулей и правки файлов всегда пишутся на одну ноду и затем
    # расходятся по lsyncd, а не теряются на round-robin.
    local admin_src="${WEB_NODES[0]}"
    local web_admin_backends=""
    web_admin_backends="${web_admin_backends}    server ${admin_src} ${WEB_IPS[$admin_src]}:80 check inter 2s fall 3 rise 2\n"
    for name in "${WEB_NODES[@]}"; do
        [[ "$name" == "$admin_src" ]] && continue
        local ip="${WEB_IPS[$name]}"
        web_admin_backends="${web_admin_backends}    server ${name} ${ip}:80 check inter 2s fall 3 rise 2 backup\n"
    done
    render_multiline "$local_haproxy_cfg" "__BCM_WEB_ADMIN_BACKENDS__" "$web_admin_backends"

    # ⚠️ S3 — active-backup, НЕ round-robin: MinIO-сайты НЕЗАВИСИМЫ (site replication,
    # не distributed). S3 multipart создаёт uploadId на одном сайте, а round-robin
    # раскидывал бы part/complete по сайтам → uploadId не найден → загрузка в Диск/CRM
    # рвётся («Could not resume file transfer»). Поэтому весь S3 → первый сайт; остальные
    # сайты — backup (горячий резерв, синхронен через site replication, подхват при
    # падении первого). Заодно даёт read-after-write консистентность (один источник).
    # Слой S3 опционален: без него фронт/бэкенд :9000 вырезаются целиком (иначе LB
    # слушал бы порт с пустым бэкендом, отдавая 503 на каждый S3-запрос).
    if s3_enabled; then
        local s3_backends="" s3_idx=0
        for name in "${S3_NODES[@]}"; do
            local ip="${S3_IPS[$name]}"
            local s3_bkp=""
            [[ $s3_idx -gt 0 ]] && s3_bkp=" backup"
            s3_backends="${s3_backends}    server ${name} ${ip}:${S3_PORT} check inter 5s fall 3 rise 2${s3_bkp}\n"
            s3_idx=$((s3_idx+1))
        done
        render_multiline "$local_haproxy_cfg" "__BCM_S3_NODES_BACKENDS__" "$s3_backends"
    else
        sed -i '/# bcm:s3-begin/,/# bcm:s3-end/d' "$local_haproxy_cfg"
    fi

    # ACME-бэкенд (Let's Encrypt HTTP-01): по серверу на каждый LB, БЕЗ check —
    # ответчик acme.sh живёт только на время выпуска, redispatch найдёт живого.
    local acme_backends=""
    for name in "${LB_NODES[@]}"; do
        local ip="${LB_IPS[$name]}"
        acme_backends="${acme_backends}    server ${name} ${ip}:${ACME_HTTP_PORT}\n"
    done
    render_multiline "$local_haproxy_cfg" "__BCM_ACME_BACKENDS__" "$acme_backends"

    # Принудительный HTTPS: в шаблоне строка с маркером bcm:force_https закомментирована;
    # при FORCE_HTTPS=1 раскомментируем (тем же sed, что и переключатель в меню 12).
    if [[ "${FORCE_HTTPS}" == "1" ]]; then
        sed -i 's|^\([[:space:]]*\)# \(http-request redirect scheme https[^#]*# bcm:force_https\)$|\1\2|' "$local_haproxy_cfg"
    fi

    # Накатить HAProxy и Keepalived на LB
    local auth_pass_lb
    auth_pass_lb=$(_bcm_rand_hex 4)

    for name in "${LB_NODES[@]}"; do
        local ip="${LB_IPS[$name]}"
        log_info "Настройка LB на $name ($ip)..."

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Настройка LB $name"
            continue
        fi

        configure_firewall_for_node "$name" "$ip" "lb"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/haproxy /etc/haproxy/certs /etc/haproxy/conf.d /etc/haproxy/backups"
        # Слой настроек оператора. ⚠️ Кладём ТОЛЬКО если его ещё нет: этот файл
        # принадлежит человеку, и повторный install.sh не имеет права его тронуть.
        # Каталог conf.d подключает сам юнит (`-f $CFGDIR`), правки переживают
        # регенерацию базового haproxy.cfg.
        bcm_ssh_copy_file "${BCM_BASE_DIR}/templates/haproxy-custom.cfg.tmpl" "$ip" "/tmp/bcm-haproxy-custom.cfg"
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/haproxy/conf.d/90-custom.cfg ] || cp /tmp/bcm-haproxy-custom.cfg /etc/haproxy/conf.d/90-custom.cfg; rm -f /tmp/bcm-haproxy-custom.cfg"
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/haproxy/certs/localhost.pem ] || (openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 -subj '/C=US/ST=State/L=City/O=Organization/CN=localhost' -keyout /tmp/localhost.key -out /tmp/localhost.crt && cat /tmp/localhost.key /tmp/localhost.crt > /etc/haproxy/certs/localhost.pem && rm -f /tmp/localhost.key /tmp/localhost.crt)"
        bcm_ssh_copy_file "$local_haproxy_cfg" "$ip" "/etc/haproxy/haproxy.cfg"

        local local_keepalived_cfg="/tmp/keepalived_lb.conf"
        cp "${BCM_BASE_DIR}/templates/keepalived_lb.conf.tmpl" "$local_keepalived_cfg"

        local state="BACKUP"
        local priority="100"
        if [[ "$name" == "${LB_NODES[0]}" ]]; then
            state="MASTER"
            priority="110"
        fi
        local peer_ip lb_pairs=()
        local _ln; for _ln in "${LB_NODES[@]}"; do lb_pairs+=("${_ln}:${LB_IPS[$_ln]}"); done
        peer_ip=$(_bcm_peers_ml "$name" "${lb_pairs[@]}")

        local iface
        iface=$(bcm_ssh_exec "$ip" "ip route | awk '/default/{print \$5; exit}'" | tr -d '[:space:]') || true
        [[ -z "$iface" ]] && iface="ens18"

        sed -i "s/__NODE_NAME__/${name}/g" "$local_keepalived_cfg"
        sed -i "s/__VRRP_STATE__/${state}/g" "$local_keepalived_cfg"
        sed -i "s/__NODE_IFACE__/${iface}/g" "$local_keepalived_cfg"
        sed -i "s/__PRIORITY__/${priority}/g" "$local_keepalived_cfg"
        render_value "$local_keepalived_cfg" "__VRRP_AUTH_PASS__" "$auth_pass_lb"
        sed -i "s/__VIP__/${VIP}/g" "$local_keepalived_cfg"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_keepalived_cfg"
        render_multiline "$local_keepalived_cfg" "__PEER_IP__" "$peer_ip"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/keepalived /etc/keepalived/conf.d"
        # Слой оператора: создаём заготовку ОДИН раз, повторный install не трогает.
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/keepalived/conf.d/90-custom.conf ] || printf '%s\n' '# Ваш слой настроек keepalived. BCM этот файл не перезаписывает.' '# Редактируется через меню BCM (5 → 11).' '#' '# ⚠️ Слой ДОПОЛНЯЮЩИЙ: заводите НОВЫЕ vrrp_script/vrrp_instance. Параметры' '#    существующих инстансов (priority, unicast_peer, notify) задаёт шаблон —' '#    повторное объявление того же имени конфликтует.' > /etc/keepalived/conf.d/90-custom.conf"
        bcm_ssh_copy_file "$local_keepalived_cfg" "$ip" "/etc/keepalived/keepalived.conf"

        # ⚠️⚠️ SELinux (Enforcing по умолчанию на Oracle/Alma 9): haproxy_t умеет биндить
        # только порты типа http_port_t (80, 443, 8443, 9000…), а порта статистики 8404
        # в этом списке НЕТ → bind падает с «cannot bind socket (Permission denied)»,
        # причём `haproxy -c` конфиг считает валидным, и в логе установки виден лишь
        # exit code сервиса. Метку ставим ДО старта; шаг идемпотентен (-a, иначе -m).
        bcm_ssh_exec_logged "$name" "$ip" "if command -v getenforce >/dev/null 2>&1 && [ \"\$(getenforce)\" != Disabled ]; then command -v semanage >/dev/null 2>&1 || dnf install -y -q policycoreutils-python-utils >/dev/null 2>&1; semanage port -a -t http_port_t -p tcp ${HAPROXY_STATS_PORT} 2>/dev/null || semanage port -m -t http_port_t -p tcp ${HAPROXY_STATS_PORT} 2>/dev/null; fi; true"

        # Журнал запросов HAProxy. ⚠️ Ставится ДО старта haproxy: rsyslog создаёт сокет
        # /var/lib/haproxy/dev/log (haproxy в chroot и штатный /dev/log ему недоступен),
        # а haproxy подключается к нему при старте — если сокета ещё нет, записи молча
        # теряются до следующего рестарта. Без этого шага на LB вообще нет журнала
        # запросов: `log /dev/log local0` в конфиге есть, а принимать некому.
        bcm_ssh_copy_file "${BCM_BASE_DIR}/templates/rsyslog-haproxy.conf.tmpl" "$ip" "/etc/rsyslog.d/49-haproxy.conf"
        bcm_ssh_exec_logged "$name" "$ip" "chmod 644 /etc/rsyslog.d/49-haproxy.conf && systemctl restart rsyslog"

        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable haproxy keepalived && systemctl restart haproxy keepalived"
    done
    rm -f "${local_haproxy_cfg:-}" "${local_keepalived_cfg:-}" 2>/dev/null

    # 3. S3 Настройка (слой опционален: без S3-нод все шаги ниже — no-op)
    s3_enabled || log_info "Слой S3 не задан — настройка MinIO пропущена."

    # Креды берём из конфига/файла ответов. Если secret не задан — генерируем случайный,
    # чтобы не оставлять общеизвестный пароль minioadminpassword.
    local s3_access_key="${S3_ACCESS_KEY:-minioadmin}"
    local s3_secret_key="${S3_SECRET_KEY:-}"
    if s3_enabled && [[ -z "$s3_secret_key" ]]; then
        s3_secret_key="$(_bcm_rand_hex 16)"
        log_warn "Secret key MinIO не задан в конфиге — сгенерирован случайный."
    fi

    # TLS для MinIO (серт + доверенный CA) — ОБЯЗАТЕЛЬНО до старта MinIO.
    configure_s3_tls

    for name in "${S3_NODES[@]}"; do
        local ip="${S3_IPS[$name]}"
        log_info "Настройка MinIO на $name ($ip)..."

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Настройка MinIO $name"
            continue
        fi

        configure_firewall_for_node "$name" "$ip" "s3"

        # Опционально: вынести хранилище MinIO на выделенный диск (если задан).
        prepare_s3_data_disk "$name" "$ip"
        local s3_data_dir="${S3_DATA_MOUNT:-/var/lib/minio}/data"

        local local_minio_cfg="/tmp/minio.env"
        cp "${BCM_BASE_DIR}/templates/minio.env.tmpl" "$local_minio_cfg"

        sed -i "s|__MINIO_VOLUMES__|${s3_data_dir}|g" "$local_minio_cfg"
        render_value "$local_minio_cfg" "__MINIO_ROOT_USER__" "$s3_access_key"
        render_value "$local_minio_cfg" "__MINIO_ROOT_PASSWORD__" "$s3_secret_key"
        sed -i "s/__MINIO_SITE_NAME__/${name}/g" "$local_minio_cfg"
        sed -i "s/__MINIO_SITE_REGION__/us-east-1/g" "$local_minio_cfg"
        sed -i "s/__MINIO_DOMAIN__/${S3_VHOST_DOMAIN}/g" "$local_minio_cfg"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/default '${s3_data_dir}' /var/log/minio"
        bcm_ssh_copy_file "$local_minio_cfg" "$ip" "/etc/default/minio"

        local local_minio_svc="/tmp/minio.service"
        cat > "$local_minio_svc" <<'EOF'
[Unit]
Description=MinIO
Documentation=https://docs.min.io
Wants=network-online.target
After=network-online.target

[Service]
User=root
Group=root
WorkingDirectory=/usr/local
EnvironmentFile=/etc/default/minio
ExecStart=/usr/local/bin/minio server $MINIO_OPTS
Restart=always
LimitNOFILE=65536
TasksMax=infinity
TimeoutStopSec=infinity
SendSIGKILL=no
StandardOutput=append:/var/log/minio/minio.log
StandardError=append:/var/log/minio/minio.log

[Install]
WantedBy=multi-user.target
EOF
        bcm_ssh_copy_file "$local_minio_svc" "$ip" "/etc/systemd/system/minio.service"

        # TLS: серт в certs-dir (MinIO авто-включает https) + доверенный CA на ноде.
        _bcm_deploy_s3_cert "$ip"
        _bcm_install_s3_ca "$ip"

        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable minio && systemctl restart minio"
        rm -f "$local_minio_cfg" "$local_minio_svc"
    done

    # Site Replication для MinIO
    if [[ "$DRY_RUN" -eq 0 && ${#S3_NODES[@]} -ge 2 ]]; then
        log_info "Настройка Site Replication для S3..."
        local s3_01_ip="${S3_IPS[${S3_NODES[0]}]}"
        local s3_02_ip="${S3_IPS[${S3_NODES[1]}]}"
        local s3_01_name="${S3_NODES[0]}"

        # Креды могут содержать спецсимволы (;, &, $, пробелы) — для удалённого
        # шелла обязательно одинарное квотирование (с экранированием самих '): иначе
        # команда обрывается на ';'/'&', а '$VAR' раскрывается на стороне ноды.
        local s3_ak_q s3_sk_q
        printf -v s3_ak_q "'%s'" "${s3_access_key//\'/\'\\\'\'}"
        printf -v s3_sk_q "'%s'" "${s3_secret_key//\'/\'\\\'\'}"

        # ⚠️ alias site1 — ТОЛЬКО реальный IP, НЕ localhost: `mc admin replicate add`
        # записывает URL алиаса как endpoint сайта в конфиг репликации. С localhost
        # site2 реплицировал бы «на site1» В САМОГО СЕБЯ → репликация site2→site1
        # мертва (массовые ошибки), а всё залитое через VIP на site2 (round-robin —
        # половина PUT'ов!) на site1 не попадает. Ловили вживую.
        # https: MinIO слушает TLS, серт SAN включает IP S3-нод, CA доверен на ноде →
        # верификация проходит без --insecure. http://…:9000 теперь вернул бы 400.
        bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc alias set site1 https://${s3_01_ip}:9000 ${s3_ak_q} ${s3_sk_q}"
        bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc alias set site2 https://${s3_02_ip}:9000 ${s3_ak_q} ${s3_sk_q}"
        bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc admin replicate add site1 site2 || true"

        # Бакет для пользовательских файлов Bitrix (/upload → S3, общий для web-нод).
        # Реплицируется на site2 благодаря Site Replication. Политика download —
        # файлы /upload в Bitrix и так веб-доступны (public-read статика).
        log_info "Создание бакета '${S3_UPLOAD_BUCKET}' для загрузок Bitrix..."
        bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc mb --ignore-existing site1/${S3_UPLOAD_BUCKET}"
        bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc anonymous set download site1/${S3_UPLOAD_BUCKET} || true"
    fi

    # 4. WEB Настройка
    local auth_pass_web
    auth_pass_web=$(_bcm_rand_hex 4)

    local local_proxysql_cfg="/tmp/proxysql.cnf"
    cp "${BCM_BASE_DIR}/templates/proxysql.cnf.tmpl" "$local_proxysql_cfg"

    # ⚠️⚠️ ВСЕ PXC-ноды сидят в HG_WRITE (writer_hostgroup), а НЕ writer→HG10 /
    # остальные→HG20. С mysql_galera_hostgroups galera-checker оставляет активным
    # writer'ом (HG_WRITE ONLINE) ноду с наибольшим weight ТОЛЬКО СРЕДИ нод,
    # СКОНФИГУРИРОВАННЫХ в writer_hostgroup; остальных он сам раскидывает в
    # backup_writer (HG11, failover-пул) и reader (HG20, writer_is_also_reader=2).
    # Нода, ЗАХАРДКоженная в HG_READ, для checker'а «выделенный reader» и НЕ
    # повышается в writer'ы НИКАКИМ весом → меню «Сменить Writer» (через вес) на ней
    # молча не срабатывало (db02 weight=1000 в HG20 → writer оставался db03; ловили
    # вживую, ProxySQL 2.6.6 + PXC 8.4, июнь 2026). Поэтому ВСЕ → HG_WRITE, writer
    # получает вес 1000, остальные 100. Проверено вживую: writer следует за весом,
    # HG11 заполнен (failover работает). См. _pxc_build_writer_sql в menu/03_pxc.sh.
    local mysql_servers=""
    for name in "${PXC_NODES[@]}"; do
        local ip="${PXC_IPS[$name]}"
        local weight="100"
        [[ "$name" == "$PXC_WRITER" ]] && weight="1000"
        mysql_servers="${mysql_servers}    { address=\"${ip}\", port=3306, hostgroup=__HG_WRITE__, max_connections=200, weight=${weight} },\n"
    done
    render_multiline "$local_proxysql_cfg" "__MYSQL_SERVERS__" "$mysql_servers"

    sed -i "s/__ADMIN_USER__/${PROXYSQL_ADMIN_USER}/g" "$local_proxysql_cfg"
    render_value "$local_proxysql_cfg" "__ADMIN_PASSWORD__" "$PROXYSQL_ADMIN_PASS"
    render_value "$local_proxysql_cfg" "__RADMIN_PASSWORD__" "$PROXYSQL_ADMIN_PASS"
    sed -i "s/__PROXY_PORT__/${PROXYSQL_PORT}/g" "$local_proxysql_cfg"
    sed -i "s/__ADMIN_PORT__/${PROXYSQL_ADMIN_PORT}/g" "$local_proxysql_cfg"
    sed -i "s/__HG_WRITE__/10/g" "$local_proxysql_cfg"
    sed -i "s/__HG_READ__/20/g" "$local_proxysql_cfg"
    sed -i "s/__HG_BACKUP_WRITE__/11/g" "$local_proxysql_cfg"
    sed -i "s/__HG_OFFLINE__/30/g" "$local_proxysql_cfg"
    sed -i "s/__MONITOR_USER__/${PROXYSQL_MONITOR_USER}/g" "$local_proxysql_cfg"
    render_value "$local_proxysql_cfg" "__MONITOR_PASS__" "$PROXYSQL_MONITOR_PASS"
    sed -i "s/__BITRIX_DB_USER__/${BITRIX_DB_USER}/g" "$local_proxysql_cfg"
    # Пользователь-читатель разделения чтений (default_hostgroup=HG_READ); active=0 → выключен.
    sed -i "s/__READER_USER__/${BITRIX_DB_USER}_ro/g" "$local_proxysql_cfg"
    sed -i "s/__READER_ACTIVE__/$( [[ "$DB_READ_SPLIT" == "1" ]] && echo 1 || echo 0 )/g" "$local_proxysql_cfg"
    render_value "$local_proxysql_cfg" "__BITRIX_DB_PASS__" "$BITRIX_DB_PASS"
    # Bitrix ходит через ProxySQL → sql_mode/time_zone сессии задаёт ProxySQL.
    # Время БД = время web (требование Bitrix), sql_mode пустой (требование Bitrix).
    render_value "$local_proxysql_cfg" "__DB_TIMEZONE__" "$(_bcm_web_timezone)"
    # Устойчивость проверки здоровья Galera к долгому DDL — те же значения, что
    # bcm_proxysql_tune.sh доводит на живых кластерах (подробности — там).
    local _hc_t _hc_m
    read -r _hc_t _hc_m <<< "$(bcm_psql_galera_hc_values)"
    sed -i "s/__GALERA_HC_TIMEOUT__/${_hc_t}/g; s/__GALERA_HC_MAX_TIMEOUTS__/${_hc_m}/g" "$local_proxysql_cfg"

    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        log_info "Настройка WEB-ноды на $name ($ip)..."

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Настройка ProxySQL и Keepalived (HA Cron) на $name"
            continue
        fi

        configure_firewall_for_node "$name" "$ip" "web"

        bcm_ssh_copy_file "$local_proxysql_cfg" "$ip" "/etc/proxysql.cnf"

        # ⚠️ Несвежий pid-файл ProxySQL после аварийного ребута не даёт ему стартовать
        # (подробности — в самом шаблоне). Без этого drop-in web-нода после жёсткого
        # сброса ВСЕГДА поднимается без ProxySQL: портал отдаёт 500 и выпадает из
        # HAProxy по L7-проверке. Ловили вживую на обеих web-нодах.
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/systemd/system/proxysql.service.d"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/templates/proxysql_stale_pid.conf.tmpl" \
            "$ip" "/etc/systemd/system/proxysql.service.d/zz-bcm-stale-pid.conf"

        local local_keepalived_web="/tmp/keepalived_web.conf"
        cp "${BCM_BASE_DIR}/templates/keepalived_web.conf.tmpl" "$local_keepalived_web"

        local state="BACKUP"
        local priority="100"
        if [[ "$name" == "${WEB_NODES[0]}" ]]; then
            state="MASTER"
            priority="110"
        fi
        local peer_ip web_pairs=()
        local _wn; for _wn in "${WEB_NODES[@]}"; do web_pairs+=("${_wn}:${WEB_IPS[$_wn]}"); done
        peer_ip=$(_bcm_peers_ml "$name" "${web_pairs[@]}")

        local iface
        iface=$(bcm_ssh_exec "$ip" "ip route | awk '/default/{print \$5; exit}'" | tr -d '[:space:]') || true
        [[ -z "$iface" ]] && iface="ens18"

        sed -i "s/__NODE_NAME__/${name}/g" "$local_keepalived_web"
        sed -i "s/__VRRP_STATE__/${state}/g" "$local_keepalived_web"
        sed -i "s/__NODE_IFACE__/${iface}/g" "$local_keepalived_web"
        sed -i "s/__VRID__/${WEB_VRID}/g" "$local_keepalived_web"
        sed -i "s/__PRIORITY__/${priority}/g" "$local_keepalived_web"
        render_value "$local_keepalived_web" "__VRRP_CRON_PASS__" "$auth_pass_web"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_keepalived_web"
        render_multiline "$local_keepalived_web" "__PEER_IP__" "$peer_ip"

        # ⚠️ cron_notify.sh ДОЛЖЕН быть на ноде ДО старта keepalived: при
        # enable_script_security keepalived проверяет notify-скрипты на этапе
        # парсинга конфига и НАВСЕГДА отключает недоступный notify (для текущей
        # загрузки). deploy_bcm раскатывает lib-скрипты позже в main(), поэтому
        # без этой копии notify_master/backup для HA-Cron (VI_56) не запускались
        # бы → начальная роль не применялась, cron_events.php тикал на ОБЕИХ
        # нодах. Копируем явно, как configure_*_redis для redis_session_notify.sh.
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /opt/bcm/bin/lib"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/cron_notify.sh" "$ip" "/opt/bcm/bin/lib/cron_notify.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/cron_notify.sh"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/keepalived /etc/keepalived/conf.d"
        # Слой оператора: создаём заготовку ОДИН раз, повторный install не трогает.
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/keepalived/conf.d/90-custom.conf ] || printf '%s\n' '# Ваш слой настроек keepalived. BCM этот файл не перезаписывает.' '# Редактируется через меню BCM (5 → 11).' '#' '# ⚠️ Слой ДОПОЛНЯЮЩИЙ: заводите НОВЫЕ vrrp_script/vrrp_instance. Параметры' '#    существующих инстансов (priority, unicast_peer, notify) задаёт шаблон —' '#    повторное объявление того же имени конфликтует.' > /etc/keepalived/conf.d/90-custom.conf"
        bcm_ssh_copy_file "$local_keepalived_web" "$ip" "/etc/keepalived/keepalived.conf"

        # Guard HA Cron: ansible bitrix-env может перезаписать /etc/crontab свежей
        # (раскомментированной) строкой cron_events, пока нода — BACKUP → агенты
        # задублируются. Раз в 10 минут переприменяем сохранённую VRRP-роль.
        bcm_ssh_exec_logged "$name" "$ip" "printf '*/10 * * * * root /opt/bcm/bin/lib/cron_notify.sh assert >/dev/null 2>&1\n' > /etc/cron.d/bcm-ha-cron-guard && chmod 644 /etc/cron.d/bcm-ha-cron-guard"

        # Guard ролей redis: роль (master/replica) задаётся ТОЛЬКО командой в момент
        # перехода VRRP и нигде не закреплена — в конфигах инстансов replicaof нет.
        # Рестарт redis или пропущенный notify оставляют узел standalone-мастером с
        # пустой базой, а keepalived без смены состояния команду не повторит: при
        # следующем переезде VIP сессии пропадут целиком (ловили вживую — реплика
        # три недели стояла мастером с 0 ключей). Раз в 10 минут сверяем роль с тем,
        # кто фактически держит VIP. Строка ставится под каждый заданный инстанс.
        local _rg=""
        [[ -n "$SESSION_VIP" ]]     && _rg+="*/10 * * * * root /opt/bcm/bin/lib/redis_session_notify.sh ASSERT ${SESSION_VIP} ${SESSION_REDIS_PORT:-6380} noeviction >/dev/null 2>&1\n"
        [[ -n "$PUSH_REDIS_VIP" ]]  && _rg+="*/10 * * * * root /opt/bcm/bin/lib/redis_session_notify.sh ASSERT ${PUSH_REDIS_VIP} ${PUSH_REDIS_PORT:-6381} allkeys-lru >/dev/null 2>&1\n"
        [[ -n "$CACHE_REDIS_VIP" ]] && _rg+="*/10 * * * * root /opt/bcm/bin/lib/redis_session_notify.sh ASSERT ${CACHE_REDIS_VIP} ${CACHE_REDIS_PORT:-6382} allkeys-lru >/dev/null 2>&1\n"
        if [[ -n "$_rg" ]]; then
            bcm_ssh_exec_logged "$name" "$ip" "printf '%b' '${_rg}' > /etc/cron.d/bcm-redis-role-guard && chmod 644 /etc/cron.d/bcm-redis-role-guard"
        fi

        # ⚠️ Каталог лога — пользователю proxysql ДО старта: ProxySQL работает не от
        # root, и в каталоге root файл errorlog ему не создать — лога не будет вовсе.
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p ${BCM_PSQL_LOG_DIR} && chown proxysql:proxysql ${BCM_PSQL_LOG_DIR} && systemctl daemon-reload && systemctl enable proxysql keepalived && systemctl restart proxysql keepalived"
        # proxysql.cnf читается только при первом старте: на повторной установке у
        # ProxySQL уже своя база, и значения шаблона до неё не доходят — ставим их
        # через admin (тем же кодом, что bcm --update на живых кластерах).
        local _tune
        if _tune="$(bcm_psql_tune_node "$ip" apply "$PROXYSQL_ADMIN_PORT" "$PROXYSQL_ADMIN_USER" "$PROXYSQL_ADMIN_PASS")"; then
            log_info "ProxySQL на $name: ${_tune}"
        else
            log_warn "ProxySQL на $name: ${_tune:-admin не ответил} — повторить: /opt/bcm/bin/lib/bcm_proxysql_tune.sh --apply"
        fi
    done
    rm -f "${local_proxysql_cfg:-}" "${local_keepalived_web:-}" 2>/dev/null
}

# ──── Подключение Push & Pull (NodeJS RTC) на web-нодах ──────────────────────
# В bitrix-env 9.x+ push-сервер устанавливается, но НЕ подключается к пулу
# автоматически. Подключение делается командой:
#   /opt/webdir/bin/bx-sites -a push_configure_nodejs -H <pool_hostname>
# которая запускает ansible-задачу (id вида pushserver_<n>): ставит пакеты,
# поднимает redis, запускает nodejs (sub-порты 8010-8015, pub 9010-9011),
# добавляет хост в группу bitrix-push и прописывает настройки модуля Bitrix.
# Каждая web-нода — отдельный single-host пул bitrix-env (ansible_connection=local),
# поэтому команда выполняется НА самой ноде. Операция идемпотентна: если хост
# уже в группе push — пропускаем.
configure_push_service() {
    log_info "Подключение Push & Pull (NodeJS RTC) на web-нодах..."

    # Скрипт, выполняемый на web-ноде: определяет pool-hostname, проверяет
    # идемпотентность и дожидается завершения ansible-задачи.
    local remote_script
    remote_script=$(cat <<'PUSH_SCRIPT'
BX=/opt/webdir/bin
WRAP="$BX/wrapper_ansible_conf"
SITES="$BX/bx-sites"
PROC="$BX/bx-process"

# bitrix-env установлен?
if [[ ! -x "$SITES" || ! -x "$WRAP" ]]; then
    echo "PUSH_SKIP: bitrix-env не установлен на ноде"
    exit 0
fi

# ⚠️ Портал ещё не развёрнут: ansible-роль push пишет секцию pull в .settings.php,
# и без него play заканчивается с error:1 (сам push-сервер при этом ставится и
# работает). На чистом кластере это НОРМА — портал приезжает миграцией позже,
# push подключается из BCM (меню 9). Ведём себя как configure_portal_db: мягкий
# пропуск с понятным сообщением, а не отказ установки.
if [[ ! -f /home/bitrix/www/bitrix/.settings.php ]]; then
    echo "PUSH_SKIP_NOPORTAL"
    exit 0
fi

# Имя хоста в пуле (строка host:<name>:<ip>:<groups>:...)
host_line=$("$WRAP" 2>/dev/null | grep '^host:' | head -1)
pool_host=$(echo "$host_line" | awk -F: '{print $2}')
[[ -z "$pool_host" ]] && pool_host=$(hostname -s)

# Уже подключён? (хост в группе push)
groups=$(echo "$host_line" | awk -F: '{print $4}')
if echo "$groups" | tr ',' '\n' | grep -qx push; then
    echo "PUSH_ALREADY_ENABLED host=$pool_host"
    exit 0
fi

out=$("$SITES" -a push_configure_nodejs -H "$pool_host" 2>&1)
task=$(echo "$out" | grep -Eo 'pushserver_[0-9]+' | head -1)
if [[ -z "$task" ]]; then
    echo "PUSH_NO_TASK host=$pool_host out=$out"
    exit 1
fi
echo "PUSH_TASK=$task host=$pool_host"

# Ждём завершения ansible-задачи (роль ставит redis/nodejs — это небыстро)
for _i in $(seq 1 90); do
    st=$("$PROC" -a status -t "$task" 2>&1)
    if echo "$st" | grep -q ':finished:'; then
        rc=$(echo "$st" | sed -nE 's/.*:finished:([0-9]+).*/\1/p' | head -1)
        if [[ "${rc:-1}" == "0" ]]; then echo "PUSH_OK"; exit 0; fi
        echo "PUSH_FAIL rc=${rc}: $st"; exit 1
    fi
    if echo "$st" | grep -qE ':(error|failed):'; then
        echo "PUSH_FAIL: $st"; exit 1
    fi
    sleep 5
done
echo "PUSH_TIMEOUT task=$task"
exit 1
PUSH_SCRIPT
)

    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Подключение push на $name ($ip): bx-sites -a push_configure_nodejs"
            continue
        fi

        log_info "Настройка push на $name ($ip) (установка пакетов/redis/nodejs — может занять пару минут)..."
        local result
        # ⚠️ || true ОБЯЗАТЕЛЕН: без него ненулевой код удалённого скрипта убивает
        # install.sh прямо на присваивании (set -e), и разбор результата ниже —
        # с его аккуратными ветками PUSH_OK/PUSH_SKIP/предупреждение — не выполняется.
        result=$(printf '%s\n' "$remote_script" | bcm_ssh_script "$ip" 2>/dev/null || true)

        # Логируем подробности на узловой лог
        mkdir -p "$NODE_LOGS_DIR" 2>/dev/null || true
        echo -e "\n=== PUSH CONFIGURE $(date '+%Y-%m-%d %H:%M:%S') ===\n${result}" \
            >> "${NODE_LOGS_DIR}/${name}.log" 2>/dev/null || true

        if echo "$result" | grep -q 'PUSH_OK'; then
            log_ok "  $name: Push & Pull подключён (sub 8010-8015, pub 9010-9011)."
        elif echo "$result" | grep -q 'PUSH_ALREADY_ENABLED'; then
            log_ok "  $name: Push & Pull уже подключён — пропуск."
        elif echo "$result" | grep -q 'PUSH_SKIP_NOPORTAL'; then
            log_warn "  $name: портал не развёрнут (.settings.php нет) — push пропущен."
            log_warn "    Подключите его после переноса портала: BCM меню 9."
        elif echo "$result" | grep -q 'PUSH_SKIP'; then
            log_warn "  $name: bitrix-env не найден, push пропущен."
        else
            log_warn "  $name: не удалось подключить push. Подробности: ${NODE_LOGS_DIR}/${name}.log"
        fi
    done
}

# ──── Redis-хранилище сессий (master-replica + плавающий VIP) ─────────────────
# Поднимает отдельный redis-инстанс под сессии Bitrix на каждой web-ноде,
# настраивает репликацию (первая web-нода — master), добавляет VRRP-инстанс
# keepalived с VIP, который «следует» за текущим master, и прописывает блок
# 'session' в bitrix/.settings.php (host=VIP). Цель: при переключении web-ноды
# клиентская сессия не теряется.
configure_session_redis() {
    if [[ -z "$SESSION_VIP" ]]; then
        log_info "SESSION_VIP не задан — настройка redis-сессий пропущена."
        return 0
    fi
    log_info "Настройка Redis-хранилища сессий (VIP ${SESSION_VIP}:${SESSION_REDIS_PORT}, master-replica)..."

    local master_node="${WEB_NODES[0]}"
    local master_ip="${WEB_IPS[$master_node]}"
    local docroot="/home/bitrix/www"
    local sess_auth_pass
    sess_auth_pass=$(_bcm_rand_hex 4)

    # systemd-юнит (одинаковый на всех узлах)
    local local_unit="/tmp/redis-session.service"
    cat > "$local_unit" <<'UNIT'
[Unit]
Description=Redis (Bitrix sessions, BCM)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/redis-server /etc/redis/redis-session.conf
User=redis
Group=bitrix
RuntimeDirectory=redis-session
RuntimeDirectoryMode=0755
LimitNOFILE=65536
Restart=always
TimeoutStartSec=30

[Install]
WantedBy=multi-user.target
UNIT

    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] redis-сессии на $name ($ip): инстанс ${SESSION_REDIS_PORT}, keepalived VRID ${SESSION_VRID}"
            continue
        fi

        log_info "  $name ($ip): разворачивание redis-инстанса сессий..."

        # 1. Конфиг redis-инстанса
        local local_redis_cfg="/tmp/redis-session-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/redis-session.conf.tmpl" "$local_redis_cfg"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_redis_cfg"
        sed -i "s/__SESSION_PORT__/${SESSION_REDIS_PORT}/g" "$local_redis_cfg"
        sed -i "s/__SESSION_MAXMEM__/${SESSION_REDIS_MAXMEM}/g" "$local_redis_cfg"
        # Реплики стартуют как replica от master; master — без replicaof
        if [[ "$name" != "$master_node" ]]; then
            echo "replicaof ${master_ip} ${SESSION_REDIS_PORT}" >> "$local_redis_cfg"
        fi

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/lib/redis-session /var/log/redis && chown redis:bitrix /var/lib/redis-session && chmod 750 /var/lib/redis-session"
        # ⚠️ Слой оператора создаём ДО базового конфига: базовый подключает его
        # через include, а при отсутствующем include-файле redis НЕ стартует
        # вовсе («Fatal error, can't open config file»). Заготовка ставится один
        # раз — повторный install.sh её не трогает.
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/redis/redis-session-custom.conf ] || printf '%s\n' '# Ваш слой настроек redis (session). BCM этот файл не перезаписывает.' '# Редактируется через меню BCM (5 → 10).' '#' '# Подключается ПОСЛЕДНИМ, поэтому заданное здесь ПЕРЕОПРЕДЕЛЯЕТ базовый конфиг.' '# ⚠️ Файл удалять нельзя: без него redis не стартует.' > /etc/redis/redis-session-custom.conf"
        bcm_ssh_copy_file "$local_redis_cfg" "$ip" "/etc/redis/redis-session.conf"
        bcm_ssh_exec "$ip" "chown redis:root /etc/redis/redis-session.conf && chmod 640 /etc/redis/redis-session.conf"
        bcm_ssh_copy_file "$local_unit" "$ip" "/etc/systemd/system/redis-session.service"
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable --now redis-session"
        rm -f "$local_redis_cfg"

        # 2. Firewall: порт сессий доступен только web-узлам
        _bcm_redis_firewall "$ip" "$SESSION_REDIS_PORT" "redis-session"

        # 3. Notify/health-скрипты для keepalived (нужны до deploy_bcm)
        bcm_ssh_exec "$ip" "mkdir -p /opt/bcm/bin/lib"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_notify.sh" "$ip" "/opt/bcm/bin/lib/redis_session_notify.sh"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_check.sh"  "$ip" "/opt/bcm/bin/lib/redis_session_check.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/redis_session_*.sh"

        # 4. VRRP-инстанс keepalived для VIP сессий (добавляем к keepalived.conf)
        local iface
        iface=$(bcm_ssh_exec "$ip" "ip route | awk '/default/{print \$5; exit}'" | tr -d '[:space:]') || true
        [[ -z "$iface" ]] && iface="ens18"

        local state="BACKUP" priority="100" peer_ip=""
        if [[ "$name" == "$master_node" ]]; then
            state="MASTER"; priority="110"
        fi
        # Все остальные web-узлы — unicast-пиры (полный меш; при 3+ нодах неполный
        # список → VRRP split-brain, см. _bcm_peers_ml).
        local web_pairs=() _wn
        for _wn in "${WEB_NODES[@]}"; do web_pairs+=("${_wn}:${WEB_IPS[$_wn]}"); done
        peer_ip=$(_bcm_peers_ml "$name" "${web_pairs[@]}")

        local local_sess_ka="/tmp/keepalived-session-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/keepalived_session.conf.tmpl" "$local_sess_ka"
        sed -i "s/__SESSION_VRID__/${SESSION_VRID}/g" "$local_sess_ka"
        sed -i "s/__VRRP_STATE__/${state}/g" "$local_sess_ka"
        sed -i "s/__NODE_IFACE__/${iface}/g" "$local_sess_ka"
        sed -i "s/__PRIORITY__/${priority}/g" "$local_sess_ka"
        render_value "$local_sess_ka" "__VRRP_AUTH_PASS__" "$sess_auth_pass"
        sed -i "s/__SESSION_VIP__/${SESSION_VIP}/g" "$local_sess_ka"
        sed -i "s/__SESSION_PORT__/${SESSION_REDIS_PORT}/g" "$local_sess_ka"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_sess_ka"
        render_multiline "$local_sess_ka" "__PEER_IP__" "$peer_ip"

        # Идемпотентно: добавляем блок, только если этого VRID ещё нет в конфиге
        if ! bcm_ssh_exec "$ip" "grep -q 'virtual_router_id ${SESSION_VRID}' /etc/keepalived/keepalived.conf 2>/dev/null"; then
            bcm_ssh_exec "$ip" "cat >> /etc/keepalived/keepalived.conf" < "$local_sess_ka"
        fi
        bcm_ssh_exec_logged "$name" "$ip" "systemctl reload keepalived 2>/dev/null || systemctl restart keepalived"
        rm -f "$local_sess_ka"

        # 5. Прописать блок 'session' в bitrix/.settings.php (если есть docroot)
        local local_php="/tmp/bcm-session-settings-${name}.php"
        cat > "$local_php" <<'PHPSNIP'
<?php
$docroot = '__DOCROOT__';
$file = $docroot . '/bitrix/.settings.php';
if (!is_file($file)) { fwrite(STDERR, "NO_SETTINGS:$file\n"); exit(2); }
$cfg = include $file;
if (!is_array($cfg)) { fwrite(STDERR, "BAD_SETTINGS\n"); exit(2); }
// ⚠️ Режим сессий и kernel-обработчик СОХРАНЯЕМ, если они уже заданы. Кластер мог
// быть переведён в `separated` (авторизация в зашифрованной cookie, основная
// сессия лениво и с блокировкой в redis) — лекарство от очереди на блокировке
// сессии, когда клиент шлёт десятки параллельных запросов (картинки чата в
// десктоп-приложении ждали по 60 с и падали с 500). Повторный install.sh
// молча вернул бы `default`, и очередь вернулась бы вместе с ним. Установщик
// отвечает только за то, КУДА ходит основная сессия (VIP redis), а не за режим.
$prevSession = (isset($cfg['session']['value']) && is_array($cfg['session']['value'])) ? $cfg['session']['value'] : array();
$sessMode = (isset($prevSession['mode']) && $prevSession['mode'] === 'separated'
    && isset($prevSession['handlers']['kernel']) && isset($cfg['crypto']['value']['crypto_key']))
    ? 'separated' : 'default';
$cfg['session'] = array(
    'value' => array(
        'mode' => $sessMode,
        'handlers' => array(
            'general' => array(
                'type' => 'redis',
                'host' => '__VIP__',
                'port' => __PORT__,
                // ⚠️ persistent=0 при плавающем VIP — см. довод в секции 'cache'
                // (configure_cache_redis): постоянные соединения превращают переезд
                // VIP в многосекундный отказ обеих web-нод. Здесь ключи читаются из
                // САМОГО обработчика (RedisSessionHandler передаёт их в пул), а не с
                // верхнего уровня, как в 'cache' — уровни у секций РАЗНЫЕ.
                'persistent' => 0,
                'timeout' => 1,
            ),
        ),
    ),
    // ⚠️ readonly=true: секция кластерная, менять её из админки нельзя. Ядро
    // (Configuration::add/setValue) молча пропускает запись в readonly-секцию,
    // поэтому случайная правка настроек сессий через UI не собьёт VIP и persistent.
    // ⚠️ От регенерации .settings.php ansible'ом bitrix-env НЕ защищает — это
    // внешняя перезапись файла целиком; её лечит повторный прогон install.sh.
    'readonly' => true,
);
// Что было задано оператором поверх нашего минимума — возвращаем: kernel-обработчик
// (без него `separated` не стартует), срок жизни и отладку режима.
if ($sessMode === 'separated') {
    $cfg['session']['value']['handlers']['kernel'] = $prevSession['handlers']['kernel'];
}
foreach (array('lifetime', 'debug') as $k) {
    if (isset($prevSession[$k])) { $cfg['session']['value'][$k] = $prevSession[$k]; }
}
// Бэкап наследует владельца и режим оригинала: сниппет исполняется от root с umask 022,
// а .settings.php — bitrix:bitrix 0640. Без наследования рядом остаётся root:root 0644:
// копия реквизитов БД, читаемая любым пользователем ноды, и «Проверка системы» Bitrix
// помечает файл недоступным для чтения/записи.
function bcm_backup_file($src, $bak) {
    if (is_file($bak) || !@copy($src, $bak)) { return; }
    @chmod($bak, @fileperms($src) & 0777);
    @chown($bak, @fileowner($src));
    @chgrp($bak, @filegroup($src));
}
$bak = $file . '.bcm-bak';
bcm_backup_file($file, $bak);
$out = "<?php\nreturn " . var_export($cfg, true) . ";\n";
if (file_put_contents($file, $out, LOCK_EX) === false) { fwrite(STDERR, "WRITE_FAIL\n"); exit(3); }
echo "SETTINGS_OK\n";
PHPSNIP
        sed -i "s#__DOCROOT__#${docroot}#g" "$local_php"
        sed -i "s/__VIP__/${SESSION_VIP}/g" "$local_php"
        sed -i "s/__PORT__/${SESSION_REDIS_PORT}/g" "$local_php"
        bcm_ssh_copy_file "$local_php" "$ip" "/tmp/bcm-session-settings.php"
        rm -f "$local_php"

        local php_res
        php_res=$(bcm_ssh_exec "$ip" "php /tmp/bcm-session-settings.php 2>&1; rm -f /tmp/bcm-session-settings.php") || true
        if echo "$php_res" | grep -q 'SETTINGS_OK'; then
            bcm_ssh_exec "$ip" "chown bitrix:bitrix ${docroot}/bitrix/.settings.php 2>/dev/null || true"
            log_ok "  $name: redis-сессии настроены, .settings.php обновлён."
        else
            log_warn "  $name: redis-инстанс поднят, но .settings.php не обновлён ($(echo "$php_res" | tr '\n' ' '))."
        fi
    done

    rm -f "${local_unit:-}"
    log_ok "Redis-хранилище сессий настроено. Master: ${master_node}, VIP: ${SESSION_VIP}:${SESSION_REDIS_PORT}."
}

# ──── Подключение портала к БД через ProxySQL/PXC ────────────────────────────
# bitrix-env создаёт «скелет» подключения (БД sitemanager, host=localhost) в
# bitrix/.settings.php сразу при установке. Здесь автоматически: переносим эту БД
# в PXC и перенаправляем .settings.php на локальный ProxySQL (127.0.0.1:PROXY_PORT)
# с пользователем кластера. Идемпотентно. Если портал ещё не развёрнут (нет
# .settings.php) — мягко пропускаем с подсказкой.
configure_portal_db() {
    log_info "Настройка подключения портала к БД (ProxySQL/PXC)..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] Перенос БД портала в PXC + .settings.php → ProxySQL на web-нодах"
        return 0
    fi

    local repoint_php="${BCM_BASE_DIR}/templates/db_repoint.php"
    local docroot="/home/bitrix/www"
    local proxy_host="127.0.0.1:${PROXYSQL_PORT}"
    local writer_ip="${PXC_IPS[$PXC_WRITER]}"
    local src="${WEB_NODES[0]}"
    local src_ip="${WEB_IPS[$src]}"

    if [[ ! -f "$repoint_php" ]]; then
        log_warn "Не найден ${repoint_php} — авто-настройка БД портала пропущена."
        return 0
    fi

    # 1. Прочитать подключение скелета bitrix-env на источнике
    bcm_ssh_copy_file "$repoint_php" "$src_ip" "/tmp/bcm_db_repoint.php"
    local rd db_name db_host res
    rd=$(bcm_ssh_exec "$src_ip" "BX_DOCROOT='${docroot}' BX_MODE=read php /tmp/bcm_db_repoint.php 2>&1") || true
    db_name=$(echo "$rd" | sed -n 's/^DB_NAME=//p' | head -1)
    db_host=$(echo "$rd" | sed -n 's/^DB_HOST=//p' | head -1)
    res=$(echo "$rd" | sed -n 's/^RESULT=//p' | head -1)

    if [[ "$res" != "OK" || -z "$db_name" ]]; then
        log_warn "Портал не развёрнут на $src (нет .settings.php) — авто-настройка БД пропущена."
        log_warn "После деплоя портала: restore сохранит .settings.php; либо в web-инсталляторе укажите host=${proxy_host}, user=${BITRIX_DB_USER}."
        return 0
    fi
    if [[ "$db_host" == "$proxy_host" ]]; then
        log_ok "Портал уже подключён через ProxySQL (host=${db_host}) — пропуск."
        return 0
    fi

    log_info "БД портала '${db_name}' (host ${db_host}) → перенос в PXC (writer ${PXC_WRITER})..."

    # 2. Создать/наполнить БД в PXC (идемпотентно) и проверить ProxySQL-роутинг
    local rscript result mig pt
    rscript=$(cat <<RS
DB='${db_name}'; WIP='${writer_ip}'; U='${BITRIX_DB_USER}'; PP='${PROXYSQL_PORT}'
# Пароль ТОЛЬКО как -p<pass> (MYSQL_PWD/defaults-file отвергаются клиентом MySQL 8
# при коннекте к PXC/ProxySQL). native auth обязателен для PXC 8 по сети. Значение
# пароля подставлено при генерации скрипта; в одинарных кавычках для remote-runtime.
# Локальные команды (mysqldump, чтение schemata) идут через сокет root — без пароля.
# PXC-safe дамп: без LOCK TABLES/FLUSH (strict mode ENFORCING), без GTID/tablespaces
DUMP_OPTS='--single-transaction --quick --skip-add-locks --skip-lock-tables --routines --triggers --events --set-gtid-purged=OFF --no-tablespaces'
EXIST=\$(mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h"\$WIP" -u"\$U" -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='\$DB'" 2>/dev/null || echo 0)
if [ "\${EXIST:-0}" -gt 0 ]; then
    echo "MIG=ALREADY_IN_PXC:\$EXIST"
elif mysql -N -e "SELECT 1 FROM information_schema.schemata WHERE schema_name='\$DB'" 2>/dev/null | grep -q 1; then
    CS=\$(mysql -N -e "SELECT default_character_set_name FROM information_schema.SCHEMATA WHERE schema_name='\$DB'" 2>/dev/null); [ -z "\$CS" ] && CS=utf8mb4
    if mysqldump \$DUMP_OPTS --default-character-set=\$CS "\$DB" > /tmp/bcm_portal.sql 2>/dev/null \
       && mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h"\$WIP" -u"\$U" -e "CREATE DATABASE IF NOT EXISTS \$DB CHARACTER SET \$CS" 2>/dev/null \
       && mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h"\$WIP" -u"\$U" --default-character-set=\$CS "\$DB" < /tmp/bcm_portal.sql 2>/dev/null; then
        echo "MIG=IMPORTED"
    else
        echo "MIG=IMPORT_FAIL"
    fi
    rm -f /tmp/bcm_portal.sql
else
    mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h"\$WIP" -u"\$U" -e "CREATE DATABASE IF NOT EXISTS \$DB CHARACTER SET utf8mb4" 2>/dev/null && echo "MIG=CREATED_EMPTY" || echo "MIG=CREATE_FAIL"
fi
PT=\$(mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h127.0.0.1 -P"\$PP" -u"\$U" "\$DB" -N -e "SELECT 1" 2>/dev/null || echo ERR)
echo "PROXY_OK=\$PT"
RS
)
    result=$(printf '%s\n' "$rscript" | bcm_ssh_script "$src_ip" 2>/dev/null) || true
    mig=$(echo "$result" | sed -n 's/^MIG=//p' | head -1)
    pt=$(echo "$result" | sed -n 's/^PROXY_OK=//p' | head -1)
    log_info "  Миграция: ${mig:-?}; ProxySQL-роутинг: ${pt:-?}"

    if [[ "$pt" != "1" ]]; then
        log_error "ProxySQL не маршрутизирует к БД '${db_name}'. .settings.php НЕ изменён (портал не сломан)."
        log_error "Проверьте mysql_servers/mysql_users ProxySQL и пользователя ${BITRIX_DB_USER} в PXC."
        return 0
    fi

    # 3. Перенаправить .settings.php на ProxySQL на всех web-нодах (единая БД)
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        bcm_ssh_copy_file "$repoint_php" "$ip" "/tmp/bcm_db_repoint.php"
        local w
        w=$(bcm_ssh_exec "$ip" "BX_DOCROOT='${docroot}' BX_MODE=write BX_DB_HOST='${proxy_host}' BX_DB_LOGIN='${BITRIX_DB_USER}' BX_DB_PASS='${BITRIX_DB_PASS}' BX_DB_NAME='${db_name}' php /tmp/bcm_db_repoint.php 2>&1; chown bitrix:bitrix '${docroot}/bitrix/.settings.php' 2>/dev/null; rm -f /tmp/bcm_db_repoint.php") || true
        if echo "$w" | grep -q 'RESULT=OK'; then
            log_ok "  $name: .settings.php → ProxySQL (${proxy_host}, user ${BITRIX_DB_USER}, db ${db_name})."
        elif echo "$w" | grep -q 'RESULT=NO_SETTINGS'; then
            log_info "  $name: .settings.php пока нет — будет разнесён lsyncd с источника."
        else
            log_warn "  $name: не удалось переписать .settings.php (${w})."
        fi
    done

    # 4. Локальный MySQL на web-нодах больше не нужен (БД живёт в PXC). После его
    #    остановки рестартим ProxySQL: при первом старте он не смог занять
    #    127.0.0.1:3306 (порт держал локальный mysqld), а этот интерфейс нужен
    #    management-проверкам bitrix-env (bx_test_mysql_opts хардкодит 127.0.0.1:3306;
    #    без него сайт висит в статусе error и bitrix-env не видит модули, в т.ч.
    #    transformer). Порядок: stop mysqld → restart proxysql → 3306 за ProxySQL.
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        bcm_ssh_exec "$ip" "systemctl disable --now mysqld 2>/dev/null || systemctl disable --now mariadb 2>/dev/null || true" >/dev/null 2>&1
        bcm_ssh_exec "$ip" "systemctl restart proxysql 2>/dev/null || true" >/dev/null 2>&1
    done

    log_ok "Подключение портала к БД настроено: ProxySQL → PXC (БД ${db_name}); ProxySQL слушает 6033+3306."
}

# ──── Деплой BCM ─────────────────────────────────────────────────────────────
deploy_bcm() {
    log_info "Развёртывание BCM на всех узлах кластера..."
    local all_nodes=()
    for name in "${LB_NODES[@]}" "${WEB_NODES[@]}" "${PXC_NODES[@]}" "${S3_NODES[@]}"; do
        all_nodes+=("$name")
    done

    for name in "${all_nodes[@]}"; do
        local ip=""
        local role=""
        if [[ -n "${LB_IPS[$name]:-}" ]]; then
            ip="${LB_IPS[$name]}"
            role="lb"
        elif [[ -n "${WEB_IPS[$name]:-}" ]]; then
            ip="${WEB_IPS[$name]}"
            role="web"
        elif [[ -n "${PXC_IPS[$name]:-}" ]]; then
            ip="${PXC_IPS[$name]}"
            role="pxc"
        elif [[ -n "${S3_IPS[$name]:-}" ]]; then
            ip="${S3_IPS[$name]}"
            role="s3"
        fi

        log_info "Копирование BCM на $name ($ip), роль: $role..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Развёртывание BCM на $name"
            continue
        fi

        bcm_deploy_to_node "$ip" "$role"

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/bitrix-cluster && chmod 700 /etc/bitrix-cluster"
        # Каталог открытых ключей поставщиков модулей. Пустой, но существующий:
        # bcm_mod_install проверяет им подписи пакетов, и без каталога подписанный
        # модуль поставить НЕЛЬЗЯ (fail-closed) — оператор упирается в это уже с
        # пакетом в руках, вместо того чтобы просто положить туда ключ.
        bcm_ssh_exec "$ip" "mkdir -p /etc/bitrix-cluster/module-keys && chmod 755 /etc/bitrix-cluster/module-keys"
        bcm_ssh_copy_file "$BCM_CONF_FILE" "$ip" "/etc/bitrix-cluster/cluster.conf"
        # cluster.conf содержит пароли БД/ProxySQL/MinIO в открытом виде — закрываем от
        # непривилегированных пользователей ноды (scp приносит ~644 по umask).
        bcm_ssh_exec "$ip" "chmod 600 /etc/bitrix-cluster/cluster.conf"
    done
}

# ──── Логирование и ротация ──────────────────────────────────────────────────
configure_local_logrotate() {
    log_info "Настройка локальной ротации логов установки..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] Настройка /etc/logrotate.d/bcm-install"
        return
    fi

    mkdir -p "$NODE_LOGS_DIR" "/var/log/bcm"

    # ⚠️ Только /bcm/logs (журналы установки): /var/log/bcm описывает bcm-node на
    # каждой ноде, включая эту, — дубль выключил бы оба набора. Содержимое — из
    # bcm_logrotate.sh, тем же кодом его приводит к текущему bcm --update.
    bcm_lr_render_install > /etc/logrotate.d/bcm-install
    log_ok "Локальная ротация логов установки настроена."
}

# ⚠️⚠️ SELinux ОБЯЗАН быть Disabled на всех узлах, и это НЕ вопрос вкуса:
# установщик bitrix-env (bitrix-env-9.sh) при включённом SELinux переписывает
# /etc/selinux/config, печатает «Please reboot the system!» и ВЫХОДИТ С КОДОМ 0,
# ничего не установив. install.sh считал шаг успешным и шёл дальше — web-ноды
# оставались без nginx/httpd/php, а падало потом на копировании nginx-сниппета
# (ловили вживую на Oracle Linux 9). Поэтому шаг обязателен ДО install_packages.
# ⚠️ В EL9 одного SELINUX=disabled в конфиге мало — ядро всё равно грузит политику;
# полное отключение даёт только параметр ядра selinux=0 (grubby) + перезагрузка.
_selinux_state() {
    bcm_ssh_exec "$1" "getenforce 2>/dev/null || echo Disabled" </dev/null | tr -d '[:space:]'
}

_selinux_wait_node() {
    local ip="$1" name="$2" i
    for ((i = 0; i < 60; i++)); do
        sleep 5
        bcm_ssh_exec "$ip" "true" </dev/null 2>/dev/null && return 0
    done
    log_error "Узел ${name} (${ip}) не вернулся после перезагрузки."
    return 1
}

configure_selinux_disabled() {
    log_info "Отключение SELinux на узлах кластера..."
    local name ip state local_pending=""
    for name in "${LB_NODES[@]}" "${WEB_NODES[@]}" "${PXC_NODES[@]}" "${S3_NODES[@]}"; do
        ip=""
        [[ -n "${LB_IPS[$name]:-}" ]]  && ip="${LB_IPS[$name]}"
        [[ -n "${WEB_IPS[$name]:-}" ]] && ip="${WEB_IPS[$name]}"
        [[ -n "${PXC_IPS[$name]:-}" ]] && ip="${PXC_IPS[$name]}"
        [[ -n "${S3_IPS[$name]:-}" ]]  && ip="${S3_IPS[$name]}"
        [[ -z "$ip" ]] && continue

        if [[ "$(_selinux_state "$ip")" == "Disabled" ]]; then
            log_ok "  ${name}: SELinux уже отключён"
            continue
        fi

        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/selinux/config ] && sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config; [ -f /etc/sysconfig/selinux ] && sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/sysconfig/selinux; command -v grubby >/dev/null 2>&1 && { grubby --update-kernel ALL --args selinux=0; grubby --update-kernel ALL --remove-args enforcing; }; setenforce 0 2>/dev/null; true"

        # Перезагрузка обязательна: Permissive не спасает — bitrix-env смотрит конфиг
        # и всё равно требует reboot. Узел, с которого запущен install.sh, перезагрузить
        # нельзя (убьёт сам установщик) — о нём сообщаем и выходим fail-closed.
        if _is_local_ip "$ip"; then
            local_pending="${name} (${ip})"
            continue
        fi

        log_info "  ${name}: перезагрузка для применения (SELinux был $(_selinux_state "$ip"))..."
        bcm_ssh_exec "$ip" "systemd-run --on-active=2 --timer-property=AccuracySec=1s /sbin/reboot >/dev/null 2>&1 || (sleep 2; reboot) &" </dev/null 2>/dev/null || true
        _selinux_wait_node "$ip" "$name" || exit 1
        state="$(_selinux_state "$ip")"
        if [[ "$state" != "Disabled" ]]; then
            log_error "  ${name}: после перезагрузки SELinux всё ещё ${state}. Проверьте параметры ядра (grubby --info=DEFAULT)."
            exit 1
        fi
        log_ok "  ${name}: SELinux отключён"
    done

    if [[ -n "$local_pending" ]]; then
        log_error "На управляющем узле ${local_pending} SELinux ещё включён."
        log_error "Перезагрузите его вручную (reboot) и повторите install.sh — сам себя установщик перезагрузить не может."
        exit 1
    fi
    log_ok "SELinux отключён на всех узлах."
}

_is_local_ip() {
    local target="$1" lip
    for lip in $(hostname -I 2>/dev/null); do
        [[ "$lip" == "$target" ]] && return 0
    done
    return 1
}

configure_remote_logging() {
    log_info "Настройка локального логирования и ротации на узлах кластера..."
    local all_nodes=()
    for name in "${LB_NODES[@]}" "${WEB_NODES[@]}" "${PXC_NODES[@]}" "${S3_NODES[@]}"; do
        all_nodes+=("$name")
    done

    for name in "${all_nodes[@]}"; do
        local ip=""
        local role=""
        if [[ -n "${LB_IPS[$name]:-}" ]]; then
            ip="${LB_IPS[$name]}"
            role="lb"
        elif [[ -n "${WEB_IPS[$name]:-}" ]]; then
            ip="${WEB_IPS[$name]}"
            role="web"
        elif [[ -n "${PXC_IPS[$name]:-}" ]]; then
            ip="${PXC_IPS[$name]}"
            role="pxc"
        elif [[ -n "${S3_IPS[$name]:-}" ]]; then
            ip="${S3_IPS[$name]}"
            role="s3"
        fi

        log_info "Настройка логирования на $name ($ip), роль: $role..."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Настройка /etc/logrotate.d/bcm-node на $name"
            continue
        fi

        # Каталоги журналов: сервисы пишут в них с первого дня.
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/log/bcm"
        case "$role" in
            # /var/log/proxysql — пользователю proxysql (ProxySQL работает не от root).
            web) bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/log/nginx /var/log/httpd /var/log/proxysql /var/log/lsyncd && { ! id proxysql >/dev/null 2>&1 || chown proxysql:proxysql /var/log/proxysql; }" ;;
            pxc) bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/log/mysql && chown -R mysql:mysql /var/log/mysql || true" ;;
            s3)  bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/log/minio" ;;
        esac

        # Набор bcm-node — из bcm_logrotate.sh: тем же кодом его приводит к текущей
        # версии bcm --update (bcm_post_update.sh). Раньше набор писал только
        # установщик, и исправление 1.0.26 до живых кластеров не доехало: старый
        # bcm-node дублировал журналы nginx/haproxy/proxysql/lsyncd, и logrotate
        # пропускал оба набора целиком. ⚠️ BCM описывает ТОЛЬКО журналы, которые
        # заводит сам (подробно — в шапке bcm_logrotate.sh; mysql ротирует свой
        # почасовой набор configure_pxc_log_rotation).
        local lr_out
        lr_out="$(bcm_lr_apply_node "$ip" "$role")" || log_warn "  ${name}: наборы logrotate не применены"
        log_info "  ${name}: logrotate — $(printf '%s' "$lr_out" | tr '\n' ';')"
    done
    log_ok "Локальная ротация логов на всех узлах успешно настроена."
}

# ──── Почасовая ротация error.log MySQL (PXC) ────────────────────────────────
# Bitrix постоянно берёт именованные блокировки, а PXC при обязательном для нас
# pxc_strict_mode=PERMISSIVE пишет на КАЖДУЮ из них варнинг WSREP «doesn't
# recommend use of GET_LOCK» — на живом портале это ~3 ГБ error.log в сутки,
# почти целиком на writer'е (ProxySQL шлёт lock-функции только туда).
# ⚠️ Отфильтровать варнинг средствами журнала НЕЛЬЗЯ: ни log_error_verbosity=1,
# ни правило log_filter_dragnet по subsystem/prio на него не действуют — Galera
# пишет эти строки мимо конвейера компонентов error log. Единственная
# альтернатива, pxc_strict_mode=DISABLED, гасит заодно и варнинги о прочих
# неподдерживаемых операциях, поэтому объём ограничивается ротацией.
configure_pxc_log_rotation() {
    log_info "Настройка почасовой ротации логов MySQL на PXC-нодах..."

    # ⚠️ Набор лежит ВНЕ /etc/logrotate.d: оттуда его подхватил бы суточный прогон
    # штатного logrotate.timer, а один и тот же файл в двух наборах logrotate
    # отвергает как дубль записи. По той же причине в bcm-node блока MySQL нет.
    # ⚠️ dateext включён глобально в /etc/logrotate.conf, поэтому нужен
    # dateformat с часом: при суточном суффиксе несколько ротаций за день дали бы
    # одно имя. copytruncate — mysqld не переоткрывает error.log по сигналу.
    local local_cfg="/tmp/bcm-logrotate-mysql.conf"
    cat > "$local_cfg" <<'CFG'
# Сгенерировано install.sh — почасовая ротация логов MySQL.
# Запускается bcm-logrotate-mysql.timer со своим файлом состояния.
/var/log/mysql/error.log /var/log/mysql/slow.log {
    hourly
    maxsize 200M
    rotate 6
    dateext
    dateformat -%Y%m%d-%H
    compress
    missingok
    notifempty
    copytruncate
}
CFG

    # ⚠️ Свой таймер обязателен: штатный logrotate.timer суточный, и директива
    # hourly сама по себе, без почасового запуска, не даёт ничего.
    local local_svc="/tmp/bcm-logrotate-mysql.service"
    cat > "$local_svc" <<'UNIT'
[Unit]
Description=Почасовая ротация error.log/slow.log MySQL (BCM)
Documentation=man:logrotate(8)

[Service]
Type=oneshot
# Копирование многосотмегабайтного лога не должно конкурировать с БД за диск.
Nice=10
IOSchedulingClass=idle
ExecStart=/usr/sbin/logrotate -s /var/lib/logrotate/bcm-mysql.status /etc/bitrix-cluster/logrotate-mysql.conf
UNIT

    local local_tmr="/tmp/bcm-logrotate-mysql.timer"
    cat > "$local_tmr" <<'UNIT'
[Unit]
Description=Почасовой запуск ротации логов MySQL (BCM)

[Timer]
OnCalendar=hourly
AccuracySec=1min
Persistent=true

[Install]
WantedBy=timers.target
UNIT

    local name ip
    for name in "${PXC_NODES[@]}"; do
        ip="${PXC_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] Почасовая ротация логов MySQL на $name ($ip)"
            continue
        fi
        log_info "  $name ($ip): раскатка почасовой ротации..."
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/bitrix-cluster /var/lib/logrotate"
        bcm_ssh_copy_file "$local_cfg" "$ip" "/etc/bitrix-cluster/logrotate-mysql.conf"
        bcm_ssh_copy_file "$local_svc" "$ip" "/etc/systemd/system/bcm-logrotate-mysql.service"
        bcm_ssh_copy_file "$local_tmr" "$ip" "/etc/systemd/system/bcm-logrotate-mysql.timer"
        bcm_ssh_exec "$ip" "chmod 644 /etc/bitrix-cluster/logrotate-mysql.conf"
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable --now bcm-logrotate-mysql.timer"
    done
    rm -f "$local_cfg" "$local_svc" "$local_tmr"
    log_ok "Почасовая ротация логов MySQL настроена на PXC-нодах."
}

# ──── Авто-восстановление PXC после полного обесточивания ────────────────────
# Раскатывает на каждую PXC-ноду агент pxc_autorecover.sh + env + systemd-юнит.
# После полной остановки кластера (отключение питания) Galera не стартует сама —
# агент при загрузке детерминированно выбирает ноду с самой свежей БД и поднимает
# кластер, соблюдая кворум. Старт mysql переходит под управление агента, поэтому
# автозапуск штатного mysql.service на PXC-нодах ОТКЛЮЧАЕТСЯ (его делает агент).
configure_pxc_autorecover() {
    log_info "Настройка авто-восстановления PXC (pxc-autorecover)..."

    # Список IP всех PXC-нод (пробел-разделённый) — общий для env всех нод.
    local pxc_ips_list="" name
    for name in "${PXC_NODES[@]}"; do
        pxc_ips_list="${pxc_ips_list}${PXC_IPS[$name]} "
    done
    pxc_ips_list="${pxc_ips_list% }"
    local writer_ip="${PXC_IPS[$PXC_WRITER]}"

    # systemd-юнит (одинаковый на всех PXC-нодах). Oneshot: агент сам стартует
    # mysql/mysql@bootstrap и держит сервис «выполненным». TimeoutStartSec — с
    # запасом над WAIT_MAJORITY(300) + BOOTSTRAP_WAIT(300).
    local local_unit="/tmp/pxc-autorecover.service"
    cat > "$local_unit" <<'UNIT'
[Unit]
Description=PXC (Galera) auto-recovery after full power loss (BCM)
After=network-online.target sshd.service
Wants=network-online.target
# ВАЖНО: НЕ ставить `Before=mysql.service`! Агент сам синхронно вызывает
# `systemctl start mysql`, а его собственный сервис ещё «activating» (oneshot).
# При ordering-зависимости mysql.service systemd ждёт завершения этого юнита →
# deadlock (mysqld на joiner'ах вообще не стартует). mysql.service всё равно
# disabled (автозапуска нет), стартом полностью владеет агент.

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/opt/bcm/bin/lib/pxc_autorecover.sh --recover
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
UNIT

    for name in "${PXC_NODES[@]}"; do
        local ip="${PXC_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] pxc-autorecover на $name ($ip): env(peers=${pxc_ips_list}), юнит, disable mysql autostart"
            continue
        fi

        log_info "  $name ($ip): раскатка агента авто-восстановления..."

        # 1. env-файл с топологией и таймаутами (per-node SELF_IP)
        local local_env="/tmp/pxc-autorecover-${name}.env"
        cat > "$local_env" <<ENV
# Сгенерировано install.sh — параметры pxc_autorecover.sh
PXC_PEERS="${pxc_ips_list}"
SELF_IP="${ip}"
PXC_WRITER_IP="${writer_ip}"
SSH_KEY="/etc/bitrix-cluster/cluster_id_rsa"
GRASTATE="/var/lib/mysql/grastate.dat"
LOG_FILE="/var/log/bcm/pxc-autorecover.log"
POS_CACHE="/run/pxc-autorecover.pos"
WAIT_ALL="120"
WAIT_MAJORITY="300"
RETRY="5"
BOOTSTRAP_WAIT="300"
PEER_PROBE_TIMEOUT="10"
ENV

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /opt/bcm/bin/lib /var/log/bcm /etc/bitrix-cluster"
        bcm_ssh_copy_file "$local_env" "$ip" "/etc/bitrix-cluster/pxc-autorecover.env"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/pxc_autorecover.sh" "$ip" "/opt/bcm/bin/lib/pxc_autorecover.sh"
        bcm_ssh_exec "$ip" "chmod 600 /etc/bitrix-cluster/pxc-autorecover.env && chmod +x /opt/bcm/bin/lib/pxc_autorecover.sh"
        bcm_ssh_copy_file "$local_unit" "$ip" "/etc/systemd/system/pxc-autorecover.service"

        # 2. Старт mysql теперь у агента: отключаем автозапуск mysql.service,
        #    включаем pxc-autorecover. Сам mysql НЕ останавливаем (он уже Synced).
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl disable mysql 2>/dev/null; systemctl enable pxc-autorecover"
        # Возврат узла, у которого mysqld упал на ходу (ABRT после оборванного IST
        # и т.п.): pxc-rejoin.service через OnFailure= у mysql.service. Загрузочный
        # агент этот случай не покрывает — см. шапку pxc_autorecover.sh.
        bcm_ssh_exec_logged "$name" "$ip" "/opt/bcm/bin/lib/pxc_autorecover.sh --install-rejoin"
        rm -f "$local_env"
    done
    rm -f "${local_unit:-}"
    log_ok "Авто-восстановление PXC настроено на всех узлах."
}

# ──── Авто-роль источника lsyncd (failover за master web-VRRP) ────────────────
# Источник lsyncd (одностороннего) должен следовать за «первичной web-нодой»
# (master web-VRRP / HA-Cron). Раскатывает на каждую web-ноду lsyncd_role.sh +
# env. Стартом lsyncd теперь владеет keepalived-notify (cron_notify.sh:
# MASTER→promote, BACKUP→demote), поэтому автозапуск штатного lsyncd.service
# ОТКЛЮЧАЕТСЯ. promote делает catch-up (rsync --update без --delete) с пиров —
# вернувшийся/перехватывающий узел не затирает наработки, сделанные на пире.
configure_lsyncd_role() {
    log_info "Настройка авто-роли источника lsyncd (следует за master web-VRRP)..."

    local web_ips_list="" name
    for name in "${WEB_NODES[@]}"; do
        web_ips_list="${web_ips_list}${WEB_IPS[$name]} "
    done
    web_ips_list="${web_ips_list% }"
    local site_path="/home/bitrix/www"
    local primary="${WEB_NODES[0]}"
    # Пока /upload зеркалится отдельным always-on инстансом на каждой web-ноде
    # (configure_lsyncd_upload_mirror), основной конфиг роли блок /upload НЕ
    # генерирует, иначе дерево толкали бы два инстанса разом. Решение — общий
    # предикат (upload_mirror_wanted), его же перечитывает сам lsyncd_role.sh на
    # каждом promote: оператор мог переключить зеркало уже после установки.
    local upload_mirror=0
    upload_mirror_wanted && upload_mirror=1

    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] lsyncd-role на $name ($ip): env(peers=${web_ips_list}), disable lsyncd autostart"
            continue
        fi
        log_info "  $name ($ip): раскатка lsyncd_role..."
        local local_env="/tmp/lsyncd-role-${name}.env"
        cat > "$local_env" <<ENV
# Сгенерировано install.sh — параметры lsyncd_role.sh
SELF_NODE="${name}"
SELF_IP="${ip}"
WEB_PEERS="${web_ips_list}"
SITE_PATH="${site_path}"
SSH_KEY="/etc/bitrix-cluster/cluster_id_rsa"
LSYNCD_CONF="/etc/lsyncd/lsyncd.conf"
CLUSTER_CONF="/etc/bitrix-cluster/cluster.conf"
LOG_FILE="/var/log/bcm/lsyncd-role.log"
UPLOAD_MIRROR="${upload_mirror}"
ENV
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /opt/bcm/bin/lib /var/log/bcm /etc/lsyncd /var/log/lsyncd /etc/bitrix-cluster"
        bcm_ssh_copy_file "$local_env" "$ip" "/etc/bitrix-cluster/lsyncd-role.env"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/lsyncd_role.sh" "$ip" "/opt/bcm/bin/lib/lsyncd_role.sh"
        bcm_ssh_exec "$ip" "chmod 600 /etc/bitrix-cluster/lsyncd-role.env && chmod +x /opt/bcm/bin/lib/lsyncd_role.sh"
        # Стартом lsyncd владеет keepalived-notify — снимаем автозапуск штатного юнита.
        bcm_ssh_exec_logged "$name" "$ip" "systemctl disable lsyncd 2>/dev/null; true"
        rm -f "$local_env"
    done

    # Начальная роль: первичная web-нода (она же web-VRRP MASTER) — источник.
    if [[ "$DRY_RUN" -eq 0 ]]; then
        log_info "  Начальный источник lsyncd: ${primary} (${WEB_IPS[$primary]})."
        for name in "${WEB_NODES[@]}"; do
            local ip="${WEB_IPS[$name]}"
            if [[ "$name" == "$primary" ]]; then
                bcm_ssh_exec "$ip" "/opt/bcm/bin/lib/lsyncd_role.sh promote" >/dev/null 2>&1 || true
            else
                bcm_ssh_exec "$ip" "/opt/bcm/bin/lib/lsyncd_role.sh demote" >/dev/null 2>&1 || true
            fi
        done
    fi
    log_ok "Авто-роль источника lsyncd настроена."
}

# ──── Зеркало /upload между web-нодами (кластер БЕЗ S3) ──────────────────────
# ⚠️⚠️ Со слоем S3 пользовательские файлы лежат в бакете и одинаково доступны всем
# web-нодам. Без S3 файл физически остаётся на ноде, принявшей загрузку: остальные
# отдают 404 (LB балансирует round-robin), а отказ этой ноды делает файл
# недоступным, хотя запись b_file — в общей БД. Основной lsyncd тут не помогает:
# он односторонний (источник→пиры) и работает только на держателе web-VRRP, а
# загрузки приходят на ЛЮБУЮ ноду. Поэтому на КАЖДОЙ web-ноде поднимается
# отдельный always-on инстанс lsyncd, зеркалящий /upload на пиров (delete=false,
# --update). Подробности и компромиссы — в шапке bin/lib/lsyncd_upload.sh.
# Вызывать ПОСЛЕ configure_lsyncd_role (нужен lsyncd-role.env) и deploy_bcm.
configure_lsyncd_upload_mirror() {
    local name ip
    if ! upload_mirror_wanted; then
        # Идемпотентность: хранилище для /upload появилось позже (свой слой S3 или
        # внешний бакет) при режиме auto — зеркало снимается, контент уходит в бакет.
        # Режим off — оператор снял зеркало сам. Чтобы держать зеркало ВМЕСТЕ с S3
        # (в бакет уходит лишь то, что попало под FILE_RULES) — меню 6 → 10, режим on.
        log_info "Зеркало /upload не требуется (режим: $(upload_mirror_mode)) — снимаю с web-нод."
        [[ "$DRY_RUN" -eq 1 ]] && return 0
        for name in "${WEB_NODES[@]}"; do
            ip="${WEB_IPS[$name]}"
            bcm_ssh_exec "$ip" "[ -x /opt/bcm/bin/lib/lsyncd_upload.sh ] && /opt/bcm/bin/lib/lsyncd_upload.sh --disable" >/dev/null 2>&1 || true
        done
        return 0
    fi

    log_info "Настройка зеркала /upload между web-нодами (режим: $(upload_mirror_mode))..."
    local ok_count=0
    for name in "${WEB_NODES[@]}"; do
        ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] зеркало /upload на $name ($ip): lsyncd_upload.sh --configure"
            continue
        fi
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/lsyncd_upload.sh" "$ip" "/opt/bcm/bin/lib/lsyncd_upload.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/lsyncd_upload.sh"
        if bcm_ssh_exec_logged "$name" "$ip" "/opt/bcm/bin/lib/lsyncd_upload.sh --configure"; then
            log_ok "  $name: зеркало /upload включено."
            ok_count=$((ok_count+1))
        else
            # Не повод валить установку (нет каталога сайта — bitrix-env не встал),
            # но и рапортовать успех нельзя: файлы останутся привязаны к одной ноде.
            log_warn "  $name: зеркало /upload НЕ включилось (нет каталога сайта или lsyncd?)."
        fi
    done
    [[ "$DRY_RUN" -eq 1 ]] && return 0
    if [[ "$ok_count" -eq ${#WEB_NODES[@]} ]]; then
        log_ok "Зеркало /upload настроено на всех web-нодах (${ok_count}/${#WEB_NODES[@]})."
    elif [[ "$ok_count" -gt 0 ]]; then
        log_warn "Зеркало /upload включено ЧАСТИЧНО (${ok_count}/${#WEB_NODES[@]}) — файлы с невключённых нод пирам не разъедутся."
        log_info "Почините недоступные ноды и переприменте: меню 6 → 10."
    else
        log_warn "Зеркало /upload НЕ включено ни на одной ноде: файлы останутся на той ноде, что приняла загрузку."
        log_info "Переприменте после развёртывания портала: меню 6 → 10."
    fi
}

# ──── Подключаемые модули ────────────────────────────────────────────────────
# Модули (веб-портал и прочие расширения) живут в /opt/bcm-modules и раскатываются
# по слоям из своих манифестов. Установщик их НЕ включает сам: что ставить —
# решает оператор (меню 16). Здесь только доводим до узлов уже включённое, чтобы
# после install.sh кластер не оказался с модулем на части нод.
# Вызывать ПОСЛЕ deploy_bcm (нужен /opt/bcm/bin/lib/bcm_modules.sh на узлах).
deploy_modules() {
    declare -f bcm_mod_list_enabled >/dev/null 2>&1 || return 0
    local enabled; enabled="$(bcm_mod_list_enabled 2>/dev/null | tr '\n' ' ')"
    if [[ -z "${enabled// }" ]]; then
        log_info "Подключаемые модули не включены — пропуск (меню 16 «Модули»)."
        return 0
    fi
    log_info "Раскатка модулей: ${enabled}"
    [[ "$DRY_RUN" -eq 1 ]] && { log_info "[DRY RUN] bcm_mod_deploy_all"; return 0; }
    bcm_mod_deploy_all || log_warn "Модули раскатаны не полностью — меню 16 → «Раскатать на узлы»."
}

# ──── Общий HA push-redis (active-active Push&Pull) ──────────────────────────
# Выделенный redis-инстанс для каналов bx-push-server, ОБЩИЙ для всех web-нод
# через плавающий PUSH_VIP (master-replica + keepalived), по образцу session-redis.
# Без этого push-серверы хранят каналы в ЛОКАЛЬНОМ redis → сообщение с одной ноды
# не доходит до подписчика на другой. Также переводит path_to_publish на node-local
# (.settings.php синкается lsyncd → путь обязан быть нод-агностичным).
configure_push_redis() {
    if [[ -z "$PUSH_REDIS_VIP" ]]; then
        log_info "PUSH_REDIS_VIP не задан — настройка общего push-redis пропущена."
        return 0
    fi
    log_info "Настройка общего push-redis (active-active, VIP ${PUSH_REDIS_VIP}:${PUSH_REDIS_PORT})..."

    local master_node="${WEB_NODES[0]}"
    local master_ip="${WEB_IPS[$master_node]}"
    local push_auth_pass
    push_auth_pass=$(_bcm_rand_hex 4)

    # КАНОНИЧЕСКИЙ signature_key — берём с источника lsyncd (WEB_NODES[0]) ОДИН раз и
    # ставим его как security.key на ВСЕХ нодах. Иначе при свежей установке bitrix-env
    # генерит свой signature_key на каждой ноде, lsyncd ещё не успел унифицировать
    # .settings.php, и репойнт по локальному ключу даст РАЗНЫЕ security.key → клиент на
    # «чужой» sub-сервер получит 4010 Wrong Channel Id.
    local push_sig=""
    if [[ "$DRY_RUN" -eq 0 ]]; then
        cat > /tmp/bcm-push-getsig.php <<'PHPSNIP'
<?php
$s=@include '/home/bitrix/www/bitrix/.settings.php';
echo is_array($s) ? ($s['pull']['value']['signature_key'] ?? '') : '';
PHPSNIP
        bcm_ssh_copy_file /tmp/bcm-push-getsig.php "$master_ip" /tmp/bcm-push-getsig.php
        push_sig=$(bcm_ssh_exec "$master_ip" "php /tmp/bcm-push-getsig.php 2>/dev/null; rm -f /tmp/bcm-push-getsig.php") || true
        rm -f /tmp/bcm-push-getsig.php
    fi

    # systemd-юнит redis-push (одинаковый на всех web)
    local local_unit="/tmp/redis-push.service"
    cat > "$local_unit" <<'UNIT'
[Unit]
Description=Redis (Bitrix push channels, BCM)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/redis-server /etc/redis/redis-push.conf
User=redis
Group=bitrix
RuntimeDirectory=redis-push
RuntimeDirectoryMode=0755
LimitNOFILE=65536
Restart=always
TimeoutStartSec=30

[Install]
WantedBy=multi-user.target
UNIT

    local name
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] push-redis на $name ($ip): инстанс ${PUSH_REDIS_PORT}, keepalived VRID ${PUSH_VRID}, репойнт push-server → VIP"
            continue
        fi
        log_info "  $name ($ip): разворачивание push-redis..."

        # 1. Конфиг redis-инстанса (replicaof master для не-master)
        local local_redis_cfg="/tmp/redis-push-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/redis-push.conf.tmpl" "$local_redis_cfg"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_redis_cfg"
        sed -i "s/__PUSH_PORT__/${PUSH_REDIS_PORT}/g" "$local_redis_cfg"
        sed -i "s/__PUSH_MAXMEM__/${PUSH_REDIS_MAXMEM}/g" "$local_redis_cfg"
        if [[ "$name" != "$master_node" ]]; then
            echo "replicaof ${master_ip} ${PUSH_REDIS_PORT}" >> "$local_redis_cfg"
        fi
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/lib/redis-push /var/log/redis && chown redis:bitrix /var/lib/redis-push && chmod 750 /var/lib/redis-push"
        # ⚠️ Слой оператора создаём ДО базового конфига: базовый подключает его
        # через include, а при отсутствующем include-файле redis НЕ стартует
        # вовсе («Fatal error, can't open config file»). Заготовка ставится один
        # раз — повторный install.sh её не трогает.
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/redis/redis-push-custom.conf ] || printf '%s\n' '# Ваш слой настроек redis (push). BCM этот файл не перезаписывает.' '# Редактируется через меню BCM (5 → 10).' '#' '# Подключается ПОСЛЕДНИМ, поэтому заданное здесь ПЕРЕОПРЕДЕЛЯЕТ базовый конфиг.' '# ⚠️ Файл удалять нельзя: без него redis не стартует.' > /etc/redis/redis-push-custom.conf"
        bcm_ssh_copy_file "$local_redis_cfg" "$ip" "/etc/redis/redis-push.conf"
        bcm_ssh_exec "$ip" "chown redis:root /etc/redis/redis-push.conf && chmod 640 /etc/redis/redis-push.conf"
        bcm_ssh_copy_file "$local_unit" "$ip" "/etc/systemd/system/redis-push.service"
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable --now redis-push"
        rm -f "$local_redis_cfg"

        # 2. Firewall: порт push-redis доступен только web-узлам
        _bcm_redis_firewall "$ip" "$PUSH_REDIS_PORT" "redis-push"

        # 3. Notify/health-скрипты для keepalived (reuse session — общие для push)
        bcm_ssh_exec "$ip" "mkdir -p /opt/bcm/bin/lib"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_notify.sh" "$ip" "/opt/bcm/bin/lib/redis_session_notify.sh"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_check.sh"  "$ip" "/opt/bcm/bin/lib/redis_session_check.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/redis_session_notify.sh /opt/bcm/bin/lib/redis_session_check.sh"

        # 4. keepalived push-инстанс (добавить идемпотентно по VRID)
        local iface peer_ip="" state="BACKUP" priority="100"
        iface=$(bcm_ssh_exec "$ip" "ip route | awk '/default/{print \$5; exit}'" | tr -d '[:space:]') || true
        [[ -z "$iface" ]] && iface="ens18"
        if [[ "$name" == "$master_node" ]]; then state="MASTER"; priority="110"; fi
        local web_pairs=() _wn
        for _wn in "${WEB_NODES[@]}"; do web_pairs+=("${_wn}:${WEB_IPS[$_wn]}"); done
        peer_ip=$(_bcm_peers_ml "$name" "${web_pairs[@]}")
        local local_push_ka="/tmp/keepalived-push-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/keepalived_push.conf.tmpl" "$local_push_ka"
        sed -i "s/__PUSH_VRID__/${PUSH_VRID}/g" "$local_push_ka"
        sed -i "s/__VRRP_STATE__/${state}/g" "$local_push_ka"
        sed -i "s/__NODE_IFACE__/${iface}/g" "$local_push_ka"
        sed -i "s/__PRIORITY__/${priority}/g" "$local_push_ka"
        render_value "$local_push_ka" "__VRRP_AUTH_PASS__" "$push_auth_pass"
        sed -i "s/__PUSH_VIP__/${PUSH_REDIS_VIP}/g" "$local_push_ka"
        sed -i "s/__PUSH_PORT__/${PUSH_REDIS_PORT}/g" "$local_push_ka"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_push_ka"
        render_multiline "$local_push_ka" "__PEER_IP__" "$peer_ip"
        if ! bcm_ssh_exec "$ip" "grep -q 'virtual_router_id ${PUSH_VRID}' /etc/keepalived/keepalived.conf 2>/dev/null"; then
            bcm_ssh_exec "$ip" "cat >> /etc/keepalived/keepalived.conf" < "$local_push_ka"
        fi
        bcm_ssh_exec_logged "$name" "$ip" "systemctl reload keepalived 2>/dev/null || systemctl restart keepalived"
        rm -f "$local_push_ka"

        # 5. Репойнт push-server: storage → PUSH_VIP:PUSH_PORT (убрать socket) И
        #    унификация security.key = pull.signature_key из .settings.php.
        #    ⚠️ Без единого ключа на ВСЕХ нодах клиент, балансируемый LB на чужой
        #    sub-сервер, получает «4010 Wrong Channel Id» (push-сервер проверяет
        #    подпись канала своим security.key; PHP подписывает signature_key —
        #    они обязаны совпадать). bitrix-env генерит свой security.key на каждой
        #    ноде → рассинхрон; выравниваем по signature_key (его уже знают клиенты).
        #    VIP/PORT передаём аргументами (НЕ sed): в php есть литерал '__PORT__'
        #    для пропуска шаблонных конфигов — его трогать нельзя.
        local local_repoint="/tmp/bcm-push-repoint.php"
        cat > "$local_repoint" <<'PHPSNIP'
<?php
$vip=$argv[1]??''; $port=(int)($argv[2]??0);
if($vip===''||$port<=0){fwrite(STDERR,"BAD_ARGS\n");exit(2);}
// Канонический signature_key передаётся аргументом (с источника lsyncd, единый для
// всех нод); фоллбэк — локальный .settings.php.
$sig=$argv[3]??'';
if($sig===''){ $sf='/home/bitrix/www/bitrix/.settings.php'; if(is_file($sf)){ $s=@include $sf; $sig=$s['pull']['value']['signature_key']??''; } }
$changed=0;
foreach (glob('/etc/push-server/push-server-{sub,pub}-*.json', GLOB_BRACE) as $f) {
    if (strpos($f,'__PORT__')!==false) continue; // пропустить шаблоны
    $j=json_decode(@file_get_contents($f),true);
    if(!is_array($j)||!isset($j['storage'])) continue;
    unset($j['storage']['socket']);
    $j['storage']['host']=$vip;
    $j['storage']['port']=$port;
    if($sig!==''){ if(!isset($j['security'])||!is_array($j['security'])) $j['security']=array(); $j['security']['key']=$sig; }
    file_put_contents($f, json_encode($j, JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES)."\n");
    $changed++;
}
echo "REPOINT_OK changed=$changed sig=".($sig!==''?substr($sig,0,8):'NONE')."\n";
PHPSNIP
        bcm_ssh_copy_file "$local_repoint" "$ip" "/tmp/bcm-push-repoint.php"
        local rp
        rp=$(bcm_ssh_exec "$ip" "php /tmp/bcm-push-repoint.php '${PUSH_REDIS_VIP}' '${PUSH_REDIS_PORT}' '${push_sig}' 2>&1; rm -f /tmp/bcm-push-repoint.php") || true
        rm -f "$local_repoint"   # после exec: на src-ноде local==remote путь (см. cache/pubpath)
        bcm_ssh_exec_logged "$name" "$ip" "systemctl restart push-server 2>/dev/null || true"
        log_info "  $name: push-server storage → ${PUSH_REDIS_VIP}:${PUSH_REDIS_PORT} (${rp})"
    done
    rm -f "${local_unit:-}"

    # 6. path_to_publish → node-local на источнике lsyncd (разъедется на остальные).
    if [[ "$DRY_RUN" -eq 0 ]]; then
        local src="${WEB_NODES[0]}"; local src_ip="${WEB_IPS[$src]}"
        local local_pub="/tmp/bcm-push-pubpath.php"
        cat > "$local_pub" <<'PHPSNIP'
<?php
$f='/home/bitrix/www/bitrix/.settings.php';
if(!is_file($f)){fwrite(STDERR,"NO_SETTINGS\n");exit(2);}
$s=include $f;
if(!isset($s['pull']['value']['path_to_publish'])){fwrite(STDERR,"NO_PULL\n");exit(2);}
$new='http://127.0.0.1:8895/bitrix/pub/';
if($s['pull']['value']['path_to_publish']===$new){echo "PUB_ALREADY\n";exit(0);}
// Бэкап наследует владельца/режим оригинала (сниппет от root, umask 022) — иначе
// root:root 0644 рядом с bitrix:bitrix 0640, и «Проверка системы» Bitrix ругается.
function bcm_backup_file($src,$bak){ if(is_file($bak)||!@copy($src,$bak)) return; @chmod($bak,@fileperms($src)&0777); @chown($bak,@fileowner($src)); @chgrp($bak,@filegroup($src)); }
bcm_backup_file($f,$f.'.bcm-bak-push');
$s['pull']['value']['path_to_publish']=$new;
file_put_contents($f,"<?php\nreturn ".var_export($s,true).";\n",LOCK_EX);
echo "PUB_OK\n";
PHPSNIP
        bcm_ssh_copy_file "$local_pub" "$src_ip" "/tmp/bcm-push-pubpath.php"
        local pubres
        pubres=$(bcm_ssh_exec "$src_ip" "php /tmp/bcm-push-pubpath.php 2>&1; rm -f /tmp/bcm-push-pubpath.php") || true
        log_info "  path_to_publish (node-local) на ${src}: ${pubres}"
        rm -f "$local_pub"
    fi

    log_ok "Общий push-redis настроен. Master: ${master_node}, VIP: ${PUSH_REDIS_VIP}:${PUSH_REDIS_PORT}."
}

# ──── Общий HA cache-redis (общий кэш Bitrix для active-active) ──────────────
# Выделенный redis-инстанс под кэш Bitrix (managed_cache + cache), ОБЩИЙ для всех
# web-нод через плавающий CACHE_VIP (master-replica + keepalived), по образцу
# session/push-redis. Делает кэш общим → инвалидация по тегам консистентна между
# нодами (иначе файловый per-node кэш: инвалидация на одной ноде не видна другой).
# В .settings.php пишется секция `cache` → CacheEngineRedis на CACHE_VIP.
configure_cache_redis() {
    if [[ -z "$CACHE_REDIS_VIP" ]]; then
        log_info "CACHE_REDIS_VIP не задан — настройка общего cache-redis пропущена."
        return 0
    fi
    log_info "Настройка общего cache-redis (VIP ${CACHE_REDIS_VIP}:${CACHE_REDIS_PORT}, master-replica)..."

    local master_node="${WEB_NODES[0]}"
    local master_ip="${WEB_IPS[$master_node]}"
    local docroot="/home/bitrix/www"
    local cache_auth_pass
    cache_auth_pass=$(_bcm_rand_hex 4)

    # systemd-юнит redis-cache (одинаковый на всех web)
    local local_unit="/tmp/redis-cache.service"
    cat > "$local_unit" <<'UNIT'
[Unit]
Description=Redis (Bitrix cache, BCM)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/redis-server /etc/redis/redis-cache.conf
User=redis
Group=bitrix
RuntimeDirectory=redis-cache
RuntimeDirectoryMode=0755
LimitNOFILE=65536
Restart=always
TimeoutStartSec=30

[Install]
WantedBy=multi-user.target
UNIT

    local name
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] cache-redis на $name ($ip): инстанс ${CACHE_REDIS_PORT}, keepalived VRID ${CACHE_VRID}"
            continue
        fi
        log_info "  $name ($ip): разворачивание cache-redis..."

        # 1. Конфиг redis-инстанса (replicaof master для не-master)
        local local_redis_cfg="/tmp/redis-cache-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/redis-cache.conf.tmpl" "$local_redis_cfg"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_redis_cfg"
        sed -i "s/__CACHE_PORT__/${CACHE_REDIS_PORT}/g" "$local_redis_cfg"
        sed -i "s/__CACHE_MAXMEM__/${CACHE_REDIS_MAXMEM}/g" "$local_redis_cfg"
        if [[ "$name" != "$master_node" ]]; then
            echo "replicaof ${master_ip} ${CACHE_REDIS_PORT}" >> "$local_redis_cfg"
        fi
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /var/lib/redis-cache /var/log/redis && chown redis:bitrix /var/lib/redis-cache && chmod 750 /var/lib/redis-cache"
        # ⚠️ Слой оператора создаём ДО базового конфига: базовый подключает его
        # через include, а при отсутствующем include-файле redis НЕ стартует
        # вовсе («Fatal error, can't open config file»). Заготовка ставится один
        # раз — повторный install.sh её не трогает.
        bcm_ssh_exec_logged "$name" "$ip" "[ -f /etc/redis/redis-cache-custom.conf ] || printf '%s\n' '# Ваш слой настроек redis (cache). BCM этот файл не перезаписывает.' '# Редактируется через меню BCM (5 → 10).' '#' '# Подключается ПОСЛЕДНИМ, поэтому заданное здесь ПЕРЕОПРЕДЕЛЯЕТ базовый конфиг.' '# ⚠️ Файл удалять нельзя: без него redis не стартует.' > /etc/redis/redis-cache-custom.conf"
        bcm_ssh_copy_file "$local_redis_cfg" "$ip" "/etc/redis/redis-cache.conf"
        bcm_ssh_exec "$ip" "chown redis:root /etc/redis/redis-cache.conf && chmod 640 /etc/redis/redis-cache.conf"
        bcm_ssh_copy_file "$local_unit" "$ip" "/etc/systemd/system/redis-cache.service"
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable --now redis-cache"
        rm -f "$local_redis_cfg"

        # 2. Firewall: порт cache-redis доступен только web-узлам
        _bcm_redis_firewall "$ip" "$CACHE_REDIS_PORT" "redis-cache"

        # 3. Notify/health-скрипты (reuse session — общие)
        bcm_ssh_exec "$ip" "mkdir -p /opt/bcm/bin/lib"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_notify.sh" "$ip" "/opt/bcm/bin/lib/redis_session_notify.sh"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/redis_session_check.sh"  "$ip" "/opt/bcm/bin/lib/redis_session_check.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/redis_session_notify.sh /opt/bcm/bin/lib/redis_session_check.sh"

        # 4. keepalived cache-инстанс (добавить идемпотентно по VRID)
        local iface peer_ip="" state="BACKUP" priority="100"
        iface=$(bcm_ssh_exec "$ip" "ip route | awk '/default/{print \$5; exit}'" | tr -d '[:space:]') || true
        [[ -z "$iface" ]] && iface="ens18"
        if [[ "$name" == "$master_node" ]]; then state="MASTER"; priority="110"; fi
        local web_pairs=() _wn
        for _wn in "${WEB_NODES[@]}"; do web_pairs+=("${_wn}:${WEB_IPS[$_wn]}"); done
        peer_ip=$(_bcm_peers_ml "$name" "${web_pairs[@]}")
        local local_cache_ka="/tmp/keepalived-cache-${name}.conf"
        cp "${BCM_BASE_DIR}/templates/keepalived_cache.conf.tmpl" "$local_cache_ka"
        sed -i "s/__CACHE_VRID__/${CACHE_VRID}/g" "$local_cache_ka"
        sed -i "s/__VRRP_STATE__/${state}/g" "$local_cache_ka"
        sed -i "s/__NODE_IFACE__/${iface}/g" "$local_cache_ka"
        sed -i "s/__PRIORITY__/${priority}/g" "$local_cache_ka"
        render_value "$local_cache_ka" "__VRRP_AUTH_PASS__" "$cache_auth_pass"
        sed -i "s/__CACHE_VIP__/${CACHE_REDIS_VIP}/g" "$local_cache_ka"
        sed -i "s/__CACHE_PORT__/${CACHE_REDIS_PORT}/g" "$local_cache_ka"
        sed -i "s/__NODE_IP__/${ip}/g" "$local_cache_ka"
        render_multiline "$local_cache_ka" "__PEER_IP__" "$peer_ip"
        if ! bcm_ssh_exec "$ip" "grep -q 'virtual_router_id ${CACHE_VRID}' /etc/keepalived/keepalived.conf 2>/dev/null"; then
            bcm_ssh_exec "$ip" "cat >> /etc/keepalived/keepalived.conf" < "$local_cache_ka"
        fi
        bcm_ssh_exec_logged "$name" "$ip" "systemctl reload keepalived 2>/dev/null || systemctl restart keepalived"
        rm -f "$local_cache_ka"
    done
    rm -f "${local_unit:-}"

    # 5. Прописать секцию 'cache' в .settings.php на источнике lsyncd (разъедется
    #    на остальные; sid фиксированный → единый неймспейс кэша на всех нодах).
    if [[ "$DRY_RUN" -eq 0 ]]; then
        local src_ip="$master_ip"
        local local_php="/tmp/bcm-cache-settings.php"
        cat > "$local_php" <<'PHPSNIP'
<?php
$f='/home/bitrix/www/bitrix/.settings.php';
if(!is_file($f)){fwrite(STDERR,"NO_SETTINGS\n");exit(2);}
$s=include $f;
if(!is_array($s)){fwrite(STDERR,"BAD_SETTINGS\n");exit(2);}
$vip=$argv[1]??''; $port=$argv[2]??'';
$s['cache']=array(
  'value'=>array(
    'type'=>array(
      'class_name'=>'\\Bitrix\\Main\\Data\\CacheEngineRedis',
      'extension'=>'redis',
    ),
    'redis'=>array(
      'host'=>$vip,
      'port'=>$port,
      'scale_mode'=>'single',
    ),
    'sid'=>'/home/bitrix/www#bcmcache01',
    // ⚠️⚠️ persistent/timeout ЧИТАЮТСЯ С ВЕРХНЕГО УРОВНЯ секции cache, НЕ из
    // подмассива 'redis' (CacheEngineRedis::configure берёт Configuration::getValue
    // ('cache') и смотрит $cacheConfig['persistent']). Положенные рядом с host/port
    // они молча игнорируются.
    // ⚠️ persistent=0 ОБЯЗАТЕЛЕН при плавающем VIP: с постоянными соединениями
    // каждый PHP-воркер держит в пуле сокет к redis-мастеру, и при переезде VIP
    // ВСЕ они разом становятся мёртвыми. Следующий запрос переиспользует такой
    // сокет и виснет на неограниченном чтении (readTimeout по умолчанию 0), обе
    // web-ноды перестают проходить health-check и HAProxy отдаёт 503. Ловили
    // вживую: переезд VIP = 19–25 с недоступности портала, с persistent=0 — 0 с.
    'persistent'=>0,
    'timeout'=>1,
  ),
  // ⚠️ readonly=true: см. довод в секции 'session' — ядро (Configuration::add/
  // setValue) молча пропускает запись в readonly-секцию, поэтому правка настроек
  // кэша из админки не собьёт кластерные значения.
  // ⚠️ НО .settings_extra.php перекрывает секции БЕЗ проверки этого флага (в
  // loadConfiguration проверки readonly нет) — класть туда настройки кэша нельзя,
  // именно так и получали CacheEngineNone вместо redis.
  'readonly'=>true,
);
// Бэкап наследует владельца/режим оригинала (сниппет от root, umask 022) — иначе
// root:root 0644 рядом с bitrix:bitrix 0640, и «Проверка системы» Bitrix ругается.
function bcm_backup_file($src,$bak){ if(is_file($bak)||!@copy($src,$bak)) return; @chmod($bak,@fileperms($src)&0777); @chown($bak,@fileowner($src)); @chgrp($bak,@filegroup($src)); }
bcm_backup_file($f,$f.'.bcm-bak-cache');
file_put_contents($f,"<?php\nreturn ".var_export($s,true).";\n",LOCK_EX);
echo "CACHE_OK\n";
PHPSNIP
        bcm_ssh_copy_file "$local_php" "$src_ip" "/tmp/bcm-cache-settings.php"
        local cres
        cres=$(bcm_ssh_exec "$src_ip" "php /tmp/bcm-cache-settings.php '${CACHE_REDIS_VIP}' '${CACHE_REDIS_PORT}' 2>&1; rm -f /tmp/bcm-cache-settings.php") || true
        # rm локального файла ТОЛЬКО после exec: при запуске install с самой src-ноды
        # локальный и удалённый путь совпадают (scp сам-в-себя), и ранний rm удалил бы
        # файл до php → «Could not open input file» (как в push-pubpath ниже).
        rm -f "$local_php"
        if echo "$cres" | grep -q 'CACHE_OK'; then
            bcm_ssh_exec "$src_ip" "chown bitrix:bitrix ${docroot}/bitrix/.settings.php 2>/dev/null || true"
            log_ok "  ${master_node}: .settings.php → кэш в Redis (${CACHE_REDIS_VIP}:${CACHE_REDIS_PORT})."
        else
            log_warn "  ${master_node}: cache-redis поднят, но .settings.php не обновлён ($(echo "$cres" | tr '\n' ' '))."
        fi
    fi

    log_ok "Общий cache-redis настроен. Master: ${master_node}, VIP: ${CACHE_REDIS_VIP}:${CACHE_REDIS_PORT}."
}

# ──── Домен портала → 127.0.0.1 на web-нодах (для self-check'ов) ─────────────
# Bitrix «Проверка системы» создаёт временный файл на ноде, где идёт админ-сессия,
# затем делает серверный HTTP-запрос к домену портала. Если домен резолвится в
# VIP/LB — запрос round-robin может попасть на ДРУГУЮ ноду (файла там нет) → 404
# (check_exec: Fail). Резолвим домен локально на каждой web-ноде. Клиентов (браузер
# админа) это не касается — они ходят через реальный DNS → VIP.
configure_portal_hosts() {
    if [[ -z "$PORTAL_DOMAIN" ]]; then
        log_info "PORTAL_DOMAIN не задан — /etc/hosts на web-нодах не правится."
        return 0
    fi
    log_info "Прописываю домен портала ${PORTAL_DOMAIN} → 127.0.0.1 на web-нодах (self-check'и)..."
    local name
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] $name ($ip): 127.0.0.1 ${PORTAL_DOMAIN} в /etc/hosts + guard"
            continue
        fi
        # Сама правка /etc/hosts — в bcm_portal_hosts.sh (одна реализация на
        # установку, guard и меню). Скрипт кладём сразу, не дожидаясь deploy_bcm:
        # запись нужна ещё до того, как портал начнёт себя проверять.
        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /opt/bcm/bin/lib"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/bin/lib/bcm_portal_hosts.sh" "$ip" "/opt/bcm/bin/lib/bcm_portal_hosts.sh"
        bcm_ssh_exec "$ip" "chmod +x /opt/bcm/bin/lib/bcm_portal_hosts.sh"

        # ⚠️⚠️ Одной записи мало — /etc/hosts затирается двумя путями, поэтому и
        # защиты две. (1) cloud-init переписывает файл на КАЖДОЙ загрузке (модуль
        # update_etc_hosts в cloud_init_modules) → boot-юнит переприменяет записи
        # сразу после cloud-init и ДО сервисов, которым они нужны. (2) ansible
        # bitrix-env может переписать файл в произвольный момент → guard раз в 10
        # минут, как bcm-ha-cron-guard для роли HA-Cron. Без boot-юнита после
        # каждой перезагрузки оставалось окно до 10 минут, в котором генератор
        # документов не находил RabbitMQ, а воркеры уходили в крэш-луп.
        bcm_ssh_exec_logged "$name" "$ip" "printf '*/10 * * * * root /opt/bcm/bin/lib/bcm_portal_hosts.sh assert >/dev/null 2>&1\n' > /etc/cron.d/bcm-portal-hosts-guard && chmod 644 /etc/cron.d/bcm-portal-hosts-guard"
        bcm_ssh_copy_file "${BCM_BASE_DIR}/templates/bcm-portal-hosts.service.tmpl" \
            "$ip" "/etc/systemd/system/bcm-portal-hosts.service"
        bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload && systemctl enable bcm-portal-hosts.service"

        if bcm_ssh_exec "$ip" "/opt/bcm/bin/lib/bcm_portal_hosts.sh assert && /opt/bcm/bin/lib/bcm_portal_hosts.sh check" >/dev/null 2>&1; then
            log_ok "  $name: ${PORTAL_DOMAIN} → 127.0.0.1 (+ guard каждые 10 мин)"
        else
            log_warn "  $name: не удалось прописать ${PORTAL_DOMAIN} → 127.0.0.1 в /etc/hosts."
        fi
    done
}

# ──── S3 virtual-host домен → S3-VIP на web-нодах (для модуля clouds) ────────
# Модуль Bitrix «Облачные хранилища» ходит на bucket.<api_host> (virtual-hosted-
# style). Чтобы серверные вызовы PHP резолвили это имя, прописываем <vhost_domain>
# и <bucket>.<vhost_domain> → S3-VIP в /etc/hosts на каждой web-ноде (перед ANSIBLE-
# блоком). MinIO при этом поднят с MINIO_DOMAIN=<vhost_domain> (см. minio.env.tmpl).
# ⚠️ Публичная отдача файлов клиентам требует НАСТОЯЩЕГО DNS (*.<vhost_domain> →
# S3-VIP) и доступного endpoint — /etc/hosts чинит только серверную сторону.
configure_s3_vhost_hosts() {
    if [[ -z "${S3_VHOST_DOMAIN}" || ${#S3_NODES[@]} -eq 0 ]]; then
        log_info "S3 vhost: пропуск (нет S3-слоя или S3_VHOST_DOMAIN пуст)."
        return 0
    fi
    local vh="${S3_VHOST_DOMAIN}" bvh="${S3_UPLOAD_BUCKET}.${S3_VHOST_DOMAIN}"
    log_info "Прописываю S3 vhost ${vh} → ${VIP} на web-нодах (модуль clouds)..."
    local name
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] $name ($ip): ${VIP} ${vh} ${bvh} в /etc/hosts"
            continue
        fi
        bcm_ssh_exec "$ip" "cp -n /etc/hosts /etc/hosts.bcm-bak 2>/dev/null; \
            sed -i '/#bcm-s3-vhost#/d' /etc/hosts; \
            if grep -q '# ANSIBLE MANAGED BLOCK' /etc/hosts; then \
                sed -i '/# ANSIBLE MANAGED BLOCK/i ${VIP} ${vh} ${bvh} #bcm-s3-vhost#' /etc/hosts; \
            else echo '${VIP} ${vh} ${bvh} #bcm-s3-vhost#' >> /etc/hosts; fi"
        log_ok "  $name: ${vh}, ${bvh} → ${VIP}"
    done
}

# ──── Web-ноды за TLS-терминатором (HAProxy) ─────────────────────────────────
# Серт на web-ноды НЕ ставится: TLS терминируется на LB, бэкенды ходят по :80.
# Чтобы Bitrix корректно жил за терминатором, на каждой web-ноде нужно:
#  1) HTTPS=on для PHP — уже работает из коробки: HAProxy шлёт X-Forwarded-Proto,
#     nginx пропускает заголовок насквозь, Apache bitrix-env имеет
#     `SetEnvIf X-Forwarded-Proto https HTTPS=on` (проверено вживую на web01);
#  2) порт в Host-заголовке к Apache: штатный vhost шлёт жёстко `Host $host:80` →
#     при https-схеме Bitrix строил бы ссылки https://домен:80. Фикс: map по
#     X-Forwarded-Proto (80/443) + sed vhost'а на $host:$bcm_backend_port —
#     повторяет логику самого bitrix-env (его ssl-vhost шлёт $host:443).
#     ⚠️ Дублировать proxy_set_header Host из site_settings НЕЛЬЗЯ — nginx шлёт
#     ОБА заголовка → Apache 400 (проверено вживую), поэтому именно sed.
#  3) реальный IP клиента: real_ip из X-Forwarded-For, доверяем только LB-нодам
#     (иначе во всех логах/защите Bitrix будет IP балансера).
# map и real_ip — в /etc/nginx/bx/settings/ (включается в http{}, апдейтами
# bitrix-env не затирается); sed vhost'а ansible может откатить при обновлении
# bitrix-env — шаг идемпотентен, повторный install.sh вернёт правку.
configure_web_behind_lb() {
    log_info "Настройка web-нод за TLS-терминатором (X-Forwarded-Proto/Host/real_ip)..."

    # nginx-сниппет один для всех web-нод
    local local_snippet="/tmp/zz-bcm-lb.conf"
    {
        cat <<'NGX'
# Сгенерировано BCM install.sh — web-нода за HAProxy (TLS терминируется на LB).
# НЕ редактировать вручную.

# Порт для Host-заголовка к Apache: 443, если клиент пришёл на LB по https
# (используется в bx/site_enabled/*.conf: proxy_set_header Host $host:$bcm_backend_port).
map $http_x_forwarded_proto $bcm_backend_port {
    default 80;
    https   443;
}

# Реальный IP клиента из X-Forwarded-For — доверяем только LB-нодам.
real_ip_header X-Forwarded-For;
real_ip_recursive on;
NGX
        local lb_name
        for lb_name in "${LB_NODES[@]}"; do
            echo "set_real_ip_from ${LB_IPS[$lb_name]};"
        done
    } > "$local_snippet"

    local name
    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] $name ($ip): zz-bcm-lb.conf + Host \$host:\$bcm_backend_port в vhost"
            continue
        fi

        bcm_ssh_copy_file "$local_snippet" "$ip" "/etc/nginx/bx/settings/zz-bcm-lb.conf"

        # vhost'ы (кроме ssl.*): $host:80 → $host:$bcm_backend_port (идемпотентно).
        # Бэкап единожды (.bcm-bak-lb). При провале nginx -t — полный откат.
        bcm_ssh_exec_logged "$name" "$ip" "
            for f in /etc/nginx/bx/site_enabled/*.conf; do
                case \"\$(basename \"\$f\")\" in ssl.*) continue ;; esac
                grep -q 'proxy_set_header Host \$host:80;' \"\$f\" || continue
                cp -n \"\$f\" \"\$f.bcm-bak-lb\"
                sed -i 's|proxy_set_header Host \$host:80;|proxy_set_header Host \$host:\$bcm_backend_port;|' \"\$f\"
            done
            if nginx -t 2>/dev/null; then
                # ⚠️ Перезагружаем конфиг ТОЛЬКО у запущенного nginx: на свежей ноде
                # (портал ещё не развёрнут) bitrix-env держит nginx.service в
                # disabled/inactive, и безусловный reload возвращает ошибку, роняя
                # весь шаг. Сниппет уже на месте — стартующий позже nginx его подхватит.
                systemctl is-active --quiet nginx && systemctl reload nginx || true
            else
                rm -f /etc/nginx/bx/settings/zz-bcm-lb.conf
                for f in /etc/nginx/bx/site_enabled/*.conf.bcm-bak-lb; do
                    [ -f \"\$f\" ] && cp \"\$f\" \"\${f%.bcm-bak-lb}\"
                done
                nginx -t && { systemctl is-active --quiet nginx && systemctl reload nginx || true; }
                echo 'BCM_NGINX_ROLLBACK'
            fi"
        log_ok "  $name: nginx настроен для работы за LB."
    done
    rm -f "${local_snippet:-}"
}

# ──── Продление SSL-сертификата (Let's Encrypt) на LB ────────────────────────
# env для ssl_certs.sh + systemd-timer на ОБА LB; реально продлевает только
# держатель VIP (защита от двойного выпуска), состояние acme синкается на peer
# при каждом деплое серта — смена VRRP-master продлению не мешает.
# Сам ВЫПУСК при install НЕ запускается (DNS домена может ещё не указывать на
# VIP) — выпуск из BCM: меню 12 → «Выпустить сертификат Let's Encrypt».
# Вызывать ПОСЛЕ deploy_bcm (нужен /opt/bcm/bin/lib/ssl_certs.sh на LB).
configure_ssl_renew() {
    log_info "Настройка авто-продления SSL (bcm-cert-renew) на LB-нодах..."

    local lb_ips_list="" name
    for name in "${LB_NODES[@]}"; do
        lb_ips_list="${lb_ips_list}${LB_IPS[$name]} "
    done
    lb_ips_list="${lb_ips_list% }"

    # web-ноды тоже получают серт (локальный nginx :443): self-check'и Bitrix идут
    # на ssl://домен:443 → 127.0.0.1 (hosts-фикс) и падают на self-signed заглушке.
    local web_ips_list=""
    for name in "${WEB_NODES[@]}"; do
        web_ips_list="${web_ips_list}${WEB_IPS[$name]} "
    done
    web_ips_list="${web_ips_list% }"

    # Дополнительные имена сертификата ([ssl] alt_names, перенесены при перезаписи
    # cluster.conf) — в env через пробел.
    local alt_names_env
    alt_names_env="$(_conf_read_key ssl alt_names | tr ',' ' ')"

    local local_service="/tmp/bcm-cert-renew.service"
    cat > "$local_service" <<'UNIT'
[Unit]
Description=BCM: renew cluster SSL certificate (Let's Encrypt)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/bcm/bin/lib/ssl_certs.sh --renew
UNIT

    local local_timer="/tmp/bcm-cert-renew.timer"
    cat > "$local_timer" <<'UNIT'
[Unit]
Description=BCM: daily SSL certificate renewal check

[Timer]
OnCalendar=daily
RandomizedDelaySec=3600
Persistent=true

[Install]
WantedBy=timers.target
UNIT

    for name in "${LB_NODES[@]}"; do
        local ip="${LB_IPS[$name]}"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_info "[DRY RUN] $name ($ip): ssl-renew.env + bcm-cert-renew.timer"
            continue
        fi

        local local_env="/tmp/ssl-renew-${name}.env"
        cat > "$local_env" <<ENV
# Сгенерировано install.sh — параметры ssl_certs.sh
SELF_NODE="${name}"
SELF_IP="${ip}"
LB_PEERS="${lb_ips_list}"
WEB_PEERS="${web_ips_list}"
DOMAIN="${PORTAL_DOMAIN}"
ALT_NAMES="${alt_names_env}"
LE_EMAIL="${LE_EMAIL}"
VIP="${VIP}"
ACME_HTTP_PORT="${ACME_HTTP_PORT}"
ACME_CA="letsencrypt"
# Метод валидации LE: http (standalone через acme_backend) | dns_cf (Cloudflare).
# Токен CF задаётся из меню 12 → 3 (не в answers — секрет), тут только дефолты.
ACME_METHOD="http"
CF_Token=""
ENV

        bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/bitrix-cluster /var/log/bcm"
        bcm_ssh_copy_file "$local_env" "$ip" "/etc/bitrix-cluster/ssl-renew.env"
        bcm_ssh_copy_file "$local_service" "$ip" "/etc/systemd/system/bcm-cert-renew.service"
        bcm_ssh_copy_file "$local_timer" "$ip" "/etc/systemd/system/bcm-cert-renew.timer"
        bcm_ssh_exec_logged "$name" "$ip" "chmod 600 /etc/bitrix-cluster/ssl-renew.env && \
            systemctl daemon-reload && systemctl enable --now bcm-cert-renew.timer"
        rm -f "$local_env"
        log_ok "  $name: таймер продления включён."
    done
    rm -f "${local_service:-}" "${local_timer:-}"
}

# ──── Резервное копирование (HA-aware, в MinIO кластера) ─────────────────────
# Бакет с versioning (история www, защита от rm -rf) + lifecycle (retention —
# средствами MinIO, не скриптами). Таймеры на ВСЕХ кандидатах, гейты по роли в
# момент запуска (Synced-реплика для БД, источник lsyncd для файлов) — см.
# bcm_backup.sh. Вызывать ПОСЛЕ deploy_bcm (нужен /opt/bcm/bin/lib/bcm_backup.sh).
configure_backup() {
    # Куда складывать копии: бакет MinIO кластера или сетевой каталог NFS.
    # ⚠️ Кластер БЕЗ слоя S3 — не повод отказываться от бэкапов: при BACKUP_TARGET=nfs
    # хранилище внешнее, и S3 не нужен вовсе. Отказываемся только когда цель — S3,
    # а слоя нет: иначе таймеры ежедневно падали бы на несуществующий endpoint.
    local bk_target="${BACKUP_TARGET:-s3}"
    # ⚠️ Цель и её параметры могли настроить ПОСЛЕ установки (меню 13 → хранилище
    # копий). Тогда cluster.conf главнее файла ответов: иначе повторный прогон
    # молча вернул бы бэкапы на свой слой S3 (или отключил их вовсе).
    local conf_target; conf_target="$(_conf_read_key backup target)"
    [[ -n "$conf_target" ]] && bk_target="$conf_target"

    # Параметры хранилища копий: [backup] → [s3_upload] → свой слой из файла ответов.
    local s3_ep s3_ak s3_sk
    s3_ep="$(_conf_read_key backup endpoint)";   [[ -z "$s3_ep" ]] && s3_ep="$(_conf_read_key s3_upload endpoint)"
    s3_ak="$(_conf_read_key backup access_key)"; [[ -z "$s3_ak" ]] && s3_ak="$(_conf_read_key s3_upload access_key)"
    s3_sk="$(_conf_read_key backup secret_key)"; [[ -z "$s3_sk" ]] && s3_sk="$(_conf_read_key s3_upload secret_key)"
    if s3_enabled; then
        # Свой слой: endpoint известен всегда, ключи — из файла ответов.
        [[ -z "$s3_ep" ]] && s3_ep="https://${VIP}:9000"
        [[ -z "$s3_ak" ]] && s3_ak="${S3_ACCESS_KEY:-minioadmin}"
        [[ -z "$s3_sk" ]] && s3_sk="${S3_SECRET_KEY}"
    fi
    local bk_bucket bk_ret bk_enc
    bk_bucket="$(_conf_read_key backup bucket)";         [[ -z "$bk_bucket" ]] && bk_bucket="${BACKUP_BUCKET}"
    bk_ret="$(_conf_read_key backup retention_days)";    [[ -z "$bk_ret" ]]    && bk_ret="${BACKUP_RETENTION_DAYS}"
    # ⚠️ enc_key НЕ перегенерируем: сменив его, мы сделали бы прежние conf-архивы
    # нерасшифровываемыми. Из конфига — приоритетно.
    bk_enc="$(_conf_read_key backup enc_key)";           [[ -z "$bk_enc" ]]    && bk_enc="${BACKUP_ENC_KEY}"

    if [[ "$bk_target" == "nfs" ]]; then
        # Параметры NFS тоже могли прийти из меню 13.
        [[ -z "${NFS_SERVER:-}" ]] && NFS_SERVER="$(_conf_read_key backup nfs_server)"
        [[ -z "${NFS_EXPORT:-}" ]] && NFS_EXPORT="$(_conf_read_key backup nfs_export)"
        [[ -z "${NFS_MOUNT:-}"  ]] && NFS_MOUNT="$(_conf_read_key backup nfs_mount)"
        [[ -z "${NFS_SUBDIR:-}" ]] && NFS_SUBDIR="$(_conf_read_key backup nfs_subdir)"
        if [[ -z "${NFS_SERVER:-}" || -z "${NFS_EXPORT:-}" ]]; then
            log_warn "BACKUP_TARGET=nfs, но NFS_SERVER/NFS_EXPORT не заданы — копирование НЕ настроено."
            log_info "Задайте их в файле ответов либо настройте хранилище через меню 13."
            return 0
        fi
    elif [[ -z "$s3_ep" || -z "$s3_ak" || -z "$s3_sk" ]]; then
        # Цель s3 без своего слоя допустима — бакет может быть у провайдера, но
        # тогда endpoint и ключи обязаны лежать в cluster.conf (их пишет меню 13).
        log_warn "Цель копий — S3, но endpoint/ключи не найдены ни в [backup], ни в [s3_upload]."
        log_info "Настройте хранилище копий через меню 13 либо укажите BACKUP_TARGET=nfs."
        return 0
    fi

    log_info "Настройка резервного копирования (цель ${bk_target}, бакет ${bk_bucket}, retention ${bk_ret}д)..."

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] цель ${bk_target}: подготовка хранилища; env+таймеры на ноды"
        return 0
    fi

    # 1. Подготовка хранилища. Для NFS её нет: каталог экспортирует внешний сервер,
    # монтирование и проверку делает сам bcm_backup.sh при каждом запуске.
    # ⚠️ Бакет, versioning и lifecycle заводим только на СВОЁМ MinIO: на бакете
    # провайдера у нас обычно scoped-ключ без прав на ilm/versioning — там это
    # делает владелец хранилища (меню 13 при настройке об этом предупреждает).
    if [[ "$bk_target" == "s3" ]] && ! s3_enabled; then
        log_info "Бакет копий внешний (${bk_bucket}) — versioning и lifecycle настраивает владелец хранилища."
    fi
    if [[ "$bk_target" == "s3" ]] && s3_enabled; then
    # Бакет: versioning + lifecycle (на первой s3-ноде, mc там уже есть)
    local s3_01_name="${S3_NODES[0]}"
    local s3_01_ip="${S3_IPS[$s3_01_name]}"
    bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc mb --ignore-existing site1/${bk_bucket} && \
        mc version enable site1/${bk_bucket}"
    # История версий www/ и срок жизни db/ и conf/ — чистится сам MinIO
    bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc ilm rule add --noncurrent-expire-days ${bk_ret} site1/${bk_bucket} 2>/dev/null; \
        mc ilm rule add --prefix 'db/' --expire-days ${bk_ret} site1/${bk_bucket} 2>/dev/null; \
        mc ilm rule add --prefix 'conf/' --expire-days ${bk_ret} site1/${bk_bucket} 2>/dev/null; true"
    # Versioning на бакете загрузок: site replication — это HA, а НЕ защита от
    # удаления/перезаписи; история версий + lifecycle закрывают эту дыру.
    bcm_ssh_exec_logged "$s3_01_name" "$s3_01_ip" "mc version enable site1/${S3_UPLOAD_BUCKET} && \
        mc ilm rule add --noncurrent-expire-days ${bk_ret} site1/${S3_UPLOAD_BUCKET} 2>/dev/null; true"
    fi

    # 2. Порядок PXC-кандидатов: реплики (по возрастанию IP) раньше writer'а
    local db_candidates=() name
    for name in $(for n in "${PXC_NODES[@]}"; do [[ "$n" != "$PXC_WRITER" ]] && echo "${PXC_IPS[$n]} $n"; done | sort | awk '{print $2}'); do
        db_candidates+=("$name")
    done
    db_candidates+=("$PXC_WRITER")

    # 3. env + юниты на ноды (роль определяет таймеры)
    local local_svc="/tmp/bcm-backup.service" local_tmr="/tmp/bcm-backup.timer"
    local layer nodes_var
    for layer in lb web pxc s3; do
        case "$layer" in
            lb)  nodes_var=("${LB_NODES[@]}") ;;
            web) nodes_var=("${WEB_NODES[@]}") ;;
            pxc) nodes_var=("${PXC_NODES[@]}") ;;
            s3)  nodes_var=("${S3_NODES[@]}") ;;
        esac
        for name in "${nodes_var[@]}"; do
            local ip=""
            case "$layer" in
                lb)  ip="${LB_IPS[$name]}" ;;
                web) ip="${WEB_IPS[$name]}" ;;
                pxc) ip="${PXC_IPS[$name]}" ;;
                s3)  ip="${S3_IPS[$name]}" ;;
            esac

            if [[ "$bk_target" == "s3" ]]; then
                # mc нужен всем (на s3 уже есть); ⚠️ /usr/local/bin/mc — на web
                # /usr/bin/mc занят Midnight Commander'ом из bitrix-env!
                bcm_ssh_exec_logged "$name" "$ip" "[ -x /usr/local/bin/mc ] || (wget -qO /usr/local/bin/mc https://dl.min.io/client/mc/release/linux-amd64/mc && chmod +x /usr/local/bin/mc) || true"
                # Доверенный CA серта MinIO (S3 теперь по https) — чтобы mc верифицировал
                # S3_ENDPOINT без --insecure; на web заодно чинит php-curl облачной отдачи.
                _bcm_install_s3_ca "$ip"
            else
                # NFS-клиент и rsync (снимки кода делаются им же).
                bcm_ssh_exec_logged "$name" "$ip" "rpm -q nfs-utils >/dev/null 2>&1 || dnf install -y -q nfs-utils; rpm -q rsync >/dev/null 2>&1 || dnf install -y -q rsync; true"
                # ⚠️ fstab с _netdev: без записи каталог не смонтируется после
                # перезагрузки, и таймер бэкапа отработает вхолостую (bcm_backup.sh
                # это заметит и откажется писать, но копий за этот день не будет).
                bcm_ssh_exec_logged "$name" "$ip" "mkdir -p '${NFS_MOUNT:-/mnt/bcm-backup}'; grep -q ' ${NFS_MOUNT:-/mnt/bcm-backup} ' /etc/fstab || echo '${NFS_SERVER}:${NFS_EXPORT} ${NFS_MOUNT:-/mnt/bcm-backup} nfs ${NFS_BACKUP_OPTIONS:-rw,hard,timeo=600,retrans=2,noatime,_netdev} 0 0' >> /etc/fstab; mountpoint -q '${NFS_MOUNT:-/mnt/bcm-backup}' || mount '${NFS_MOUNT:-/mnt/bcm-backup}' || true"
            fi
            # xtrabackup — только PXC
            if [[ "$layer" == "pxc" ]]; then
                bcm_ssh_exec_logged "$name" "$ip" "rpm -q percona-xtrabackup-84 >/dev/null 2>&1 || (percona-release enable pxb-84-lts release; dnf install -y percona-xtrabackup-84)"
            fi

            # ранг PXC-кандидата
            local db_rank=0 i
            for i in "${!db_candidates[@]}"; do
                [[ "${db_candidates[$i]}" == "$name" ]] && db_rank="$i"
            done

            # ⚠️ Значения — в ОДИНАРНЫХ кавычках: секрет MinIO может содержать
            # '$' и т.п. — в двойных кавычках source раскрыл бы его как
            # переменную (ловили вживую: «OfTX: unbound variable»).
            local s3_ak_esc="${s3_ak//\'/\'\\\'\'}"
            local s3_sk_esc="${s3_sk//\'/\'\\\'\'}"
            local local_env="/tmp/backup-${name}.env"
            cat > "$local_env" <<ENV
# Сгенерировано install.sh — параметры bcm_backup.sh
SELF_NODE='${name}'
ROLE='${layer}'
S3_ENDPOINT='${s3_ep}'
S3_ACCESS='${s3_ak_esc}'
S3_SECRET='${s3_sk_esc}'
BUCKET='${bk_bucket}'
ENC_KEY='${bk_enc}'
RETENTION_DAYS='${bk_ret}'
DB_RANK='${db_rank}'
DB_STAGGER='180'
SITE_PATH='/home/bitrix/www'
MC_BIN='/usr/local/bin/mc'
LOG_FILE='/var/log/bcm/backup.log'
BACKUP_TARGET='${bk_target}'
NFS_SERVER='${NFS_SERVER:-}'
NFS_EXPORT='${NFS_EXPORT:-}'
NFS_MOUNT='${NFS_MOUNT:-/mnt/bcm-backup}'
NFS_SUBDIR='${NFS_SUBDIR:-}'
ENV
            bcm_ssh_exec_logged "$name" "$ip" "mkdir -p /etc/bitrix-cluster /var/log/bcm"
            bcm_ssh_copy_file "$local_env" "$ip" "/etc/bitrix-cluster/backup.env"
            bcm_ssh_exec "$ip" "chmod 600 /etc/bitrix-cluster/backup.env"
            rm -f "$local_env"

            # Таймеры: conf — все ноды; db — pxc; files — web. Окна разнесены,
            # Persistent=true догоняет пропущенное после простоя.
            local types=("conf:02:10") t
            [[ "$layer" == "pxc" ]] && types+=("db:03:10")
            [[ "$layer" == "web" ]] && types+=("files:04:30")
            # ⚠️ Ротация нужна ТОЛЬКО для NFS: на S3 старое удаляет lifecycle бакета.
            # Ставим её на одну ноду (первую web), иначе каждая нода чистила бы общее
            # хранилище параллельно.
            [[ "$bk_target" == "nfs" && "$name" == "${WEB_NODES[0]}" ]] && types+=("prune:05:30")
            for t in "${types[@]}"; do
                local typ="${t%%:*}" at="${t#*:}"
                # X-BCM-Owner — метка «юнит наш»: systemd игнорирует ключи с
                # префиксом X-, а уборка лишних таймеров (bcm_backup_setup.sh) по
                # ней отличает свои юниты от чужих с тем же префиксом имени —
                # под bcm-backup-* попадают и таймеры модулей.
                cat > "$local_svc" <<UNIT
[Unit]
Description=BCM backup: ${typ}
After=network-online.target
X-BCM-Owner=core

[Service]
Type=oneshot
ExecStart=/opt/bcm/bin/lib/bcm_backup.sh --${typ}
UNIT
                cat > "$local_tmr" <<UNIT
[Unit]
Description=BCM backup timer: ${typ}
X-BCM-Owner=core

[Timer]
OnCalendar=*-*-* ${at}:00
RandomizedDelaySec=600
Persistent=true

[Install]
WantedBy=timers.target
UNIT
                bcm_ssh_copy_file "$local_svc" "$ip" "/etc/systemd/system/bcm-backup-${typ}.service"
                bcm_ssh_copy_file "$local_tmr" "$ip" "/etc/systemd/system/bcm-backup-${typ}.timer"
            done
            # ⚠️ Поимённо, а не по маске bcm-backup-*: под неё попадают таймеры
            # модулей (портал ставит bcm-backup-verify), а чужими юнитами
            # распоряжается их владелец — не установщик ядра.
            local enable_units=""; for t in "${types[@]}"; do enable_units+="bcm-backup-${t%%:*}.timer "; done
            bcm_ssh_exec_logged "$name" "$ip" "systemctl daemon-reload; for u in ${enable_units}; do systemctl enable --now \"\$u\"; done"
            log_ok "  $name (${layer}): бэкап настроен (rank=${db_rank})."
        done
    done
    rm -f "${local_svc:-}" "${local_tmr:-}"
    log_ok "Резервное копирование настроено. Offsite-копию настройте отдельно (меню 13)."
}

# Проверить, является ли локальный хост частью кластера
is_local_node_part_of_cluster() {
    local local_ips
    local_ips=$(hostname -I 2>/dev/null || echo "")
    for ip in $local_ips; do
        for node in "${!LB_IPS[@]}"; do
            [[ "${LB_IPS[$node]}" == "$ip" ]] && return 0
        done
        for node in "${!WEB_IPS[@]}"; do
            [[ "${WEB_IPS[$node]}" == "$ip" ]] && return 0
        done
        for node in "${!PXC_IPS[@]}"; do
            [[ "${PXC_IPS[$node]}" == "$ip" ]] && return 0
        done
        for node in "${!S3_IPS[@]}"; do
            [[ "${S3_IPS[$node]}" == "$ip" ]] && return 0
        done
    done
    return 1
}

# ──── Финальная фиксация состояния web-нод ───────────────────────────────────
# ⚠️ Выполняется ПОСЛЕДНИМ шагом — после того, как осела фоновая активность
# bitrix-env/ansible. Идемпотентно приводит web-ноды к нужному финальному виду:
#   1) Локальный mysqld выключен (БД живёт в PXC через ProxySQL). configure_portal_db
#      уже гасит его, но bitrix-env-ansible (особенно асинхронный хвост push на
#      host_not_in_pool — ловили на web02) повторно ВКЛЮЧАЕТ и СТАРТУЕТ mysqld
#      ПОСЛЕ него → он падает на занятом ProxySQL'ем 127.0.0.1:3306 (failed+enabled).
#      Переприменяем disable/stop + reset-failed в самом конце, затем restart
#      proxysql (interfaces биндятся только при старте → так 3306 гарантированно
#      за ProxySQL для management-проверок bitrix-env).
#   2) HA-Cron: переприменяем сохранённую VRRP-роль (cron_notify.sh assert) — тот
#      же ansible-хвост мог перезаписать /etc/crontab свежей раскомментированной
#      строкой cron_events на BACKUP-ноде. Роль уже записана notify'ем (cron_notify.sh
#      раскатан до старта keepalived в configure_services), поэтому assert сходится
#      сразу, не дожидаясь 10-минутного guard'а.
finalize_web_nodes() {
    log_info "Финальная фиксация состояния web-нод (локальный mysqld выключен, HA-Cron роль)..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_info "[DRY RUN] disable+stop+reset-failed mysqld, restart proxysql, cron_notify.sh assert, разделение чтений (DB_READ_SPLIT=${DB_READ_SPLIT}) на web-нодах"
        return 0
    fi
    # ── Ре-ассерт подключения БД портала к ProxySQL (ПОСЛЕДНИМ, после оседания ansible).
    # ⚠️⚠️ Корень бага (ловили вживую при добавлении web03, июнь 2026): на НОВОЙ ноде
    # configure_push_service запускает `bx-sites -a push_configure_nodejs`, ansible-хвост
    # которого РЕГЕНЕРИРУЕТ .settings.php к скелету bitrix-env (host=localhost, login
    # bitrix0), а promote-catch-up lsyncd (`rsync --update` с пиров) затаскивает этот
    # СВЕЖИЙ скелет на источник → портал теряет PXC-подключение на ВСЕХ web. А затем
    # выключение локального mysqld давало 500 (localhost + mysqld off, данные-то в PXC).
    # configure_portal_db отрабатывает РАНЬШЕ этого хвоста, поэтому ассерт повторяем здесь.
    # ⚠️ Fail-closed: НЕ выключаем mysqld, пока БД не подтверждена на ProxySQL.
    local repoint_php="${BCM_BASE_DIR}/templates/db_repoint.php"
    local fz_docroot="/home/bitrix/www"
    local fz_proxy_host="127.0.0.1:${PROXYSQL_PORT}"
    local fz_src_ip="${WEB_IPS[${WEB_NODES[0]}]}"
    # 2 = портала нет (гасить mysqld можно); 1 = БД на ProxySQL (можно); 0 = НЕ на ProxySQL (НЕ гасить)
    local fz_db_ok=2
    if [[ -f "$repoint_php" ]]; then
        bcm_ssh_copy_file "$repoint_php" "$fz_src_ip" "/tmp/bcm_db_repoint.php"
        local fz_rd fz_res fz_dbn fz_dbh
        fz_rd=$(bcm_ssh_exec "$fz_src_ip" "BX_DOCROOT='${fz_docroot}' BX_MODE=read php /tmp/bcm_db_repoint.php 2>&1") || true
        fz_res=$(echo "$fz_rd" | sed -n 's/^RESULT=//p' | head -1)
        fz_dbn=$(echo "$fz_rd" | sed -n 's/^DB_NAME=//p' | head -1)
        fz_dbh=$(echo "$fz_rd" | sed -n 's/^DB_HOST=//p' | head -1)
        if [[ "$fz_res" == "OK" && -n "$fz_dbn" ]]; then
            if [[ "$fz_dbh" == "$fz_proxy_host" ]]; then
                fz_db_ok=1
                log_ok "  Портал уже подключён через ProxySQL (${fz_dbh})."
            else
                # БД сброшена не на ProxySQL — репойнтим, но только если ProxySQL реально к ней маршрутизирует.
                local fz_pt
                fz_pt=$(bcm_ssh_exec "$fz_src_ip" "mysql --default-auth=mysql_native_password -p'${BITRIX_DB_PASS}' -h127.0.0.1 -P'${PROXYSQL_PORT}' -u'${BITRIX_DB_USER}' '${fz_dbn}' -N -e 'SELECT 1' 2>/dev/null || echo ERR" | tr -d '[:space:]') || true
                if [[ "$fz_pt" == "1" ]]; then
                    log_warn "  Подключение БД портала сброшено на '${fz_dbh}' (ansible/скелет) — восстанавливаю → ProxySQL на всех web."
                    local fz_n fz_ip fz_w
                    for fz_n in "${WEB_NODES[@]}"; do
                        fz_ip="${WEB_IPS[$fz_n]}"
                        bcm_ssh_copy_file "$repoint_php" "$fz_ip" "/tmp/bcm_db_repoint.php"
                        fz_w=$(bcm_ssh_exec "$fz_ip" "BX_DOCROOT='${fz_docroot}' BX_MODE=write BX_DB_HOST='${fz_proxy_host}' BX_DB_LOGIN='${BITRIX_DB_USER}' BX_DB_PASS='${BITRIX_DB_PASS}' BX_DB_NAME='${fz_dbn}' php /tmp/bcm_db_repoint.php 2>&1; chown bitrix:bitrix '${fz_docroot}/bitrix/.settings.php' 2>/dev/null; rm -f /tmp/bcm_db_repoint.php") || true
                        echo "$fz_w" | grep -q 'RESULT=OK' && log_ok "    ${fz_n}: .settings.php → ProxySQL." || log_warn "    ${fz_n}: репойнт БД не удался (${fz_w})."
                    done
                    fz_db_ok=1
                else
                    fz_db_ok=0
                    log_error "  БД портала на '${fz_dbh}', ProxySQL НЕ маршрутизирует к '${fz_dbn}' — локальный mysqld НЕ выключаю (иначе портал ляжет). Разберитесь с ProxySQL/PXC и повторите."
                fi
            fi
        fi
        bcm_ssh_exec "$fz_src_ip" "rm -f /tmp/bcm_db_repoint.php" >/dev/null 2>&1 || true
    fi

    for name in "${WEB_NODES[@]}"; do
        local ip="${WEB_IPS[$name]}"
        if [[ "$fz_db_ok" != "0" ]]; then
            bcm_ssh_exec "$ip" "systemctl disable --now mysqld 2>/dev/null || systemctl disable --now mariadb 2>/dev/null || true; systemctl reset-failed mysqld 2>/dev/null || true" >/dev/null 2>&1
        fi
        bcm_ssh_exec "$ip" "systemctl restart proxysql 2>/dev/null || true" >/dev/null 2>&1
        bcm_ssh_exec "$ip" "[ -x /opt/bcm/bin/lib/cron_notify.sh ] && /opt/bcm/bin/lib/cron_notify.sh assert 2>/dev/null || true" >/dev/null 2>&1
        # Домен портала → 127.0.0.1: ansible bitrix-env мог перезаписать /etc/hosts
        # уже после configure_portal_hosts, поэтому переприменяем последним шагом.
        bcm_ssh_exec "$ip" "[ -x /opt/bcm/bin/lib/bcm_portal_hosts.sh ] && /opt/bcm/bin/lib/bcm_portal_hosts.sh assert 2>/dev/null || true" >/dev/null 2>&1
        # Разделение чтений: файлы модуля + className/reader в .settings.php. Только при
        # подтверждённой БД на ProxySQL (иначе нечего маршрутизировать) и ДО снятия
        # эталона сторожем — эталон обязан содержать уже включённый маршрутизатор.
        # Пользователь-читатель в PXC и ProxySQL посеян раньше (configure_services).
        if [[ "$fz_db_ok" == "1" && "$DB_READ_SPLIT" == "1" ]]; then
            local fz_dr fz_st
            fz_dr=$(bcm_ssh_exec "$ip" "[ -x /opt/bcm/bin/lib/bcm_dbrouter.sh ] && /opt/bcm/bin/lib/bcm_dbrouter.sh --install-files && /opt/bcm/bin/lib/bcm_dbrouter.sh --settings enable 2>&1" 2>&1) || true
            if echo "$fz_dr" | grep -q 'className=Bcm'; then
                fz_st=$(bcm_ssh_exec "$ip" "/opt/bcm/bin/lib/bcm_dbrouter.sh --selftest 2>/dev/null | sed -n 's/^RESULT=//p'" 2>/dev/null | tr -d '[:space:]') || fz_st=""
                if [[ "$fz_st" == "OK" ]]; then
                    log_ok "  $name: разделение чтений включено (самопроверка: reader ≠ writer)."
                else
                    log_warn "  $name: разделение чтений включено, но самопроверка вернула '${fz_st:-?}' — проверьте: bcm → 4 → 8 → статус."
                fi
            else
                log_warn "  $name: разделение чтений НЕ включено (${fz_dr//$'\n'/ }) — включите позже: bcm → 4 → 8."
            fi
        fi
        # Сторож настроек портала. ⚠️ Эталон снимается ЗДЕСЬ, последним шагом:
        # к этому моменту .settings.php уже приведён к кластерному виду (БД на
        # ProxySQL, кэш и сессии на VIP), а ansible bitrix-env отработал. Снимать
        # раньше — значит зафиксировать в эталоне скелет. Ставим только там, где
        # БД подтверждена: иначе эталоном стал бы заведомо нерабочий конфиг.
        if [[ "$fz_db_ok" != "0" ]]; then
            bcm_ssh_exec "$ip" "[ -x /opt/bcm/bin/lib/bcm_settings_guard.sh ] && /opt/bcm/bin/lib/bcm_settings_guard.sh --install 2>/dev/null || true" >/dev/null 2>&1
        fi
        if [[ "$fz_db_ok" == "0" ]]; then
            log_warn "  $name: mysqld ОСТАВЛЕН включённым (БД портала не на ProxySQL); ProxySQL/HA-Cron переприменены."
        else
            log_ok "  $name: локальный mysqld выключен, ProxySQL перезапущен, HA-Cron роль переприменена."
        fi
    done
}

# ──── Главная функция ────────────────────────────────────────────────────────
main() {
    if [[ -n "$ANSWERS_FILE" ]]; then
        load_answers_file
    else
        collect_topology_interactive
    fi

    # Валидация
    if [[ ${#LB_NODES[@]} -lt 2 ]]; then
        log_error "Количество LB-нод должно быть не менее 2."
        exit 1
    fi
    if [[ ${#WEB_NODES[@]} -lt 2 ]]; then
        log_error "Количество WEB-нод должно быть не менее 2."
        exit 1
    fi
    if [[ ${#PXC_NODES[@]} -lt 3 ]]; then
        log_error "Количество PXC-нод должно быть не менее 3."
        exit 1
    fi
    if [[ $(( ${#PXC_NODES[@]} % 2 )) -eq 0 ]]; then
        log_error "Количество PXC-нод должно быть нечетным (для кворума)."
        exit 1
    fi
    # S3 — опциональный слой: 0 (выключен) либо 2+ (site replication). Одна нода
    # запрещена: всё хранилище файлов портала оказалось бы без резерва.
    if [[ ${#S3_NODES[@]} -eq 1 ]]; then
        log_error "S3-нода задана одна. Допустимо 0 (слой отключён) либо 2 и более."
        exit 1
    fi
    if ! s3_enabled; then
        warn_s3_disabled
    fi

    validate_secrets

    validate_connectivity

    # Защита от отката инструментария BCM (до любых изменений на кластере).
    check_bcm_no_downgrade

    # Ключ шифрования conf-бэкапов: при повторном install сохраняем существующий
    # (новый ключ сделал бы старые архивы нерасшифровываемыми).
    # ⚠️ || true ОБЯЗАТЕЛЕН: на ЧИСТОЙ управляющей машине cluster.conf ещё нет →
    # sed выходит с 2, pipefail отдаёт этот код всей подстановке, и под set -e
    # install.sh умирает БЕЗ сообщения (stderr sed уже отброшен в /dev/null).
    if [[ -z "$BACKUP_ENC_KEY" ]]; then
        BACKUP_ENC_KEY=$(sed -n 's/^enc_key = //p' /etc/bitrix-cluster/cluster.conf 2>/dev/null | head -1 || true)
    fi
    [[ -z "$BACKUP_ENC_KEY" ]] && BACKUP_ENC_KEY=$(_bcm_rand_hex 16)

    # Создаём временную директорию для конфигурации локально
    mkdir -p "$BCM_CONF_DIR"
    chmod 700 "$BCM_CONF_DIR"

    write_conf

    configure_local_logrotate

    deploy_ssh_keys

    configure_selinux_disabled

    install_packages

    configure_services

    configure_portal_hosts
    configure_s3_vhost_hosts

    configure_web_behind_lb

    configure_pxc_autorecover

    configure_push_service

    configure_session_redis

    configure_portal_db

    deploy_bcm

    deploy_modules

    configure_ssl_renew

    configure_backup

    configure_lsyncd_role

    configure_lsyncd_upload_mirror

    configure_push_redis

    configure_cache_redis

    configure_remote_logging

    configure_pxc_log_rotation

    # Финальная фиксация web-нод — ПОСЛЕДНИМ шагом (после оседания bitrix-env-ansible)
    finalize_web_nodes

    # Создать маркер установки и перенести конфигурацию локально, если хост в кластере
    if [[ "$DRY_RUN" -eq 0 ]]; then
        if is_local_node_part_of_cluster; then
            log_info "Копирование конфигурации в системный каталог /etc/bitrix-cluster (так как локальный хост входит в кластер)..."
            mkdir -p /etc/bitrix-cluster
            chmod 700 /etc/bitrix-cluster
            mkdir -p /etc/bitrix-cluster/module-keys
            chmod 755 /etc/bitrix-cluster/module-keys
            cp "$BCM_CONF_FILE" "/etc/bitrix-cluster/cluster.conf"
            chmod 600 "/etc/bitrix-cluster/cluster.conf"
            cp "$BCM_SSH_KEY" "/etc/bitrix-cluster/cluster_id_rsa"
            cp "${BCM_SSH_KEY}.pub" "/etc/bitrix-cluster/cluster_id_rsa.pub"
            chmod 600 "/etc/bitrix-cluster/cluster_id_rsa"
            chmod 644 "/etc/bitrix-cluster/cluster_id_rsa.pub"
            touch /etc/bitrix-cluster/.cluster_installed
        fi
        # Удаляем локальные временные файлы с машины управления
        rm -rf "$BCM_CONF_DIR"
    fi

    if ! s3_enabled; then
        echo
        warn_s3_disabled
        echo
    fi

    log_ok "Установка кластера Bitrix завершена успешно!"
}

main "$@"
