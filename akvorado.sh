#!/usr/bin/env bash
# Akvorado: установка и управление пользователями веб-интерфейса (Ubuntu 24.04).
#   sudo bash akvorado.sh                 меню
#   sudo bash akvorado.sh install         новая установка (существующую не перезаписывает)
#   sudo bash akvorado.sh list            список пользователей
#   sudo bash akvorado.sh enable ЛОГИН    включить пароль на уже установленном Akvorado
#   sudo bash akvorado.sh add ЛОГИН       добавить пользователя
#   sudo bash akvorado.sh passwd ЛОГИН    сменить пароль
#   sudo bash akvorado.sh del ЛОГИН       удалить пользователя
#   sudo bash akvorado.sh data            объём и период данных в ClickHouse
#   sudo bash akvorado.sh purge "ОТ" "ДО" удалить данные за период (время UTC) или purge all
# Tested baseline: Akvorado 2026.12.0 + ClickHouse 24.8.14.39.
set -Eeuo pipefail
umask 077

readonly AKVORADO_VERSION="2026.12.0"
readonly CLICKHOUSE_IMAGE="clickhouse/clickhouse-server:24.8.14.39"
readonly DEFAULT_INSTALL_DIR="/opt/akvorado"
readonly LOG_DIR="/var/log"

info() { printf '\n[INFO] %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

readonly MANAGE_PATH="/usr/local/sbin/akvorado-manage"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SELF

# ====================== Установка ======================
do_install() {
[[ -r /etc/os-release ]] || die "Не найден /etc/os-release"
. /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 24.04 ]] ||
  die "Поддерживается Ubuntu 24.04 LTS. Обнаружено: ${PRETTY_NAME:-unknown}"

# ---------- Interactive parameters (can also be preseeded via environment) ----------
prompt() {
  local var="$1" label="$2" default="$3" value
  read -r -p "$label [$default]: " value
  printf -v "$var" '%s' "${value:-$default}"
}

prompt INSTALL_DIR "Каталог установки" "${INSTALL_DIR:-$DEFAULT_INSTALL_DIR}"
prompt BIND_IP "IPv4/IPv6 адрес сервера Akvorado для приёма Flow (0.0.0.0 = все интерфейсы)" "${BIND_IP:-$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')}"
[[ -n "$BIND_IP" ]] || BIND_IP="0.0.0.0"

echo
echo "Тип входящего потока:"
echo "  1) IPFIX"
echo "  2) NetFlow"
echo "  3) sFlow"
prompt FLOW_KIND "Выбор (1/2/3)" "${FLOW_KIND:-1}"
case "$FLOW_KIND" in
  1|ipfix|IPFIX) FLOW_KIND="ipfix"; FLOW_DECODER="netflow"; DEFAULT_PORT=4739 ;;
  2|netflow|NetFlow)
    FLOW_KIND="netflow"; FLOW_DECODER="netflow"; DEFAULT_PORT=2055
    echo
    echo "Версия NetFlow:"
    echo "  5) NetFlow v5 — поддерживается"
    echo "  9) NetFlow v9 — поддерживается"
    prompt NETFLOW_VERSION "Выбор версии (5/9)" "${NETFLOW_VERSION:-9}"
    case "$NETFLOW_VERSION" in
      5|9) ;;
      *) die "Неподдерживаемый выбор NetFlow: $NETFLOW_VERSION. Допустимо: 5 или 9." ;;
    esac
    ;;
  3|sflow|sFlow) FLOW_KIND="sflow"; FLOW_DECODER="sflow"; DEFAULT_PORT=6343 ;;
  *) die "Неизвестный тип Flow: $FLOW_KIND" ;;
esac

prompt FLOW_PORT "UDP порт коллектора" "${FLOW_PORT:-$DEFAULT_PORT}"
prompt FLOW_RETENTION_DAYS "Сколько дней хранить исходные потоки (агрегаты остаются 90 дней)" "${FLOW_RETENTION_DAYS:-7}"
prompt EXPORTER_IP "IP адрес экспортёра (SNMP и разрешённый источник Flow; * = все, Enter = значение в скобках)" "${EXPORTER_IP:-192.168.1.1}"
echo
echo "Создание пользователей веб-интерфейса Akvorado (Traefik Basic Auth)."
prompt WEB_USER_COUNT "Количество пользователей (1-20)" "${WEB_USER_COUNT:-1}"
[[ "$WEB_USER_COUNT" =~ ^[0-9]+$ ]] && (( WEB_USER_COUNT >= 1 && WEB_USER_COUNT <= 20 )) ||
  die "Количество пользователей должно быть от 1 до 20."
declare -a WEB_USERS=() WEB_PASSWORDS=()
declare -A WEB_USER_SEEN=()
for ((i=1; i<=WEB_USER_COUNT; i++)); do
  read -r -p "Логин пользователя #$i: " user
  [[ "$user" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die "Логин: только латинские буквы, цифры, точка, дефис и подчёркивание (до 32 символов)."
  [[ -z "${WEB_USER_SEEN[$user]+x}" ]] || die "Пользователь $user уже добавлен. Логины должны быть уникальными."
  WEB_USER_SEEN[$user]=1
  read -r -s -p "Пароль для $user (любая длина, до 72 байт): " password; echo
  read -r -s -p "Повтори пароль для $user: " password_confirm; echo
  [[ "$password" == "$password_confirm" ]] || die "Пароли пользователя $user не совпадают."
  password_bytes="$(LC_ALL=C printf '%s' "$password" | wc -c)"
  (( password_bytes >= 1 && password_bytes <= 72 )) ||
    die "Пароль пользователя $user не должен быть пустым или длиннее 72 байт (ограничение bcrypt)."
  WEB_USERS+=("$user")
  WEB_PASSWORDS+=("$password")
done
unset password password_confirm user

echo
echo "SNMP community. Введи community MikroTik/экспортёра."
echo "Оставь пустым, если SNMP не нужен: имена экспортёра и интерфейсов будут общими (static)."
if [[ ${SNMP_COMMUNITY+x} ]]; then
  : # use environment value
else
  read -r -s -p "SNMP v2c community (пусто = отключить SNMP): " SNMP_COMMUNITY
  echo
fi

echo
echo "Режим семплирования:"
echo "  1) Без семплирования: default-sampling-rate = 1"
echo "  2) Коэффициент по умолчанию, только если его нет в IPFIX (fallback)"
echo "  3) Принудительно заменить коэффициент из IPFIX (override)"
prompt SAMPLING_MODE "Выбор (1/2/3)" "${SAMPLING_MODE:-1}"
case "$SAMPLING_MODE" in
  1|none|no) SAMPLING_MODE="default"; SAMPLING_RATE="1" ;;
  2|default|fallback)
    SAMPLING_MODE="default"
    prompt SAMPLING_RATE "Default sampling rate (например 100; 1 = без семплирования)" "${SAMPLING_RATE:-100}"
    ;;
  3|override|force)
    SAMPLING_MODE="override"
    prompt SAMPLING_RATE "Принудительный sampling rate (например 100)" "${SAMPLING_RATE:-100}"
    ;;
  *) die "Неизвестный режим sampling: $SAMPLING_MODE" ;;
esac

if [[ "$FLOW_KIND" == "sflow" && "$SAMPLING_MODE" == "default" ]]; then
  info "sFlow передаёт sampling rate в самих пакетах: значение по умолчанию применяется, только если в пакете 0. Чтобы заменить его, выбери режим 3."
fi

# ---------- Validate user input ----------
if [[ "$EXPORTER_IP" == "*" ]]; then EXPORTER_IP=""; fi
python3 - "$BIND_IP" "$EXPORTER_IP" "$FLOW_PORT" "$SAMPLING_RATE" "$FLOW_RETENTION_DAYS" <<'PY'
import ipaddress, sys
bind, exporter, port, rate, retention = sys.argv[1:]
try:
    ipaddress.ip_address(bind)
except ValueError:
    raise SystemExit(f"Некорректный BIND_IP: {bind}")
if exporter:
    try:
        ipaddress.ip_address(exporter)
    except ValueError:
        raise SystemExit(f"Некорректный EXPORTER_IP: {exporter}")
if not port.isdigit() or not 1 <= int(port) <= 65535:
    raise SystemExit(f"Некорректный UDP порт: {port}")
if not rate.isdigit() or int(rate) < 1:
    raise SystemExit(f"Sampling rate должен быть целым числом >= 1: {rate}")
if not retention.isdigit() or not 1 <= int(retention) <= 3650:
    raise SystemExit(f"Срок хранения должен быть целым числом от 1 до 3650 дней: {retention}")
PY

[[ "$INSTALL_DIR" == /* ]] || die "INSTALL_DIR должен быть абсолютным путём."
[[ ! -e "$INSTALL_DIR" ]] || die "$INSTALL_DIR уже существует. Для защиты данных скрипт не перезаписывает существующую установку."
readonly LOG_FILE="${LOG_DIR}/install-akvorado-${FLOW_KIND}.log"
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1
on_error() {
  local rc=$?
  local line="${BASH_LINENO[0]:-${LINENO}}"
  echo >&2
  printf '[ERROR] Ошибка в строке %s, код %s. Лог: %s\n' "$line" "$rc" "$LOG_FILE" >&2
  exit "$rc"
}
trap on_error ERR

info "Параметры установки"
printf '  Akvorado version : %s\n' "$AKVORADO_VERSION"
printf '  Install dir      : %s\n' "$INSTALL_DIR"
printf '  Collector bind   : %s:%s/udp\n' "$BIND_IP" "$FLOW_PORT"
printf '  Flow type        : %s (decoder: %s)\n' "$FLOW_KIND" "$FLOW_DECODER"
printf '  Exporter IP      : %s\n' "${EXPORTER_IP:-all}"
printf '  SNMP             : %s\n' "$([[ -n "${SNMP_COMMUNITY:-}" ]] && echo enabled || echo disabled)"
printf '  Sampling         : %s / %s\n' "$SAMPLING_MODE" "$SAMPLING_RATE"

# ---------- CPU / resources ----------
info "Проверка CPU и ресурсов"
CPU_FLAGS="$(awk -F: '/^flags/{print $2; exit}' /proc/cpuinfo)"
grep -qw sse4_2 <<<"$CPU_FLAGS" || die "CPU не поддерживает SSE4.2. ClickHouse 24.8.14.39 на нём не запустится."
if grep -qw avx <<<"$CPU_FLAGS"; then
  info "CPU поддерживает AVX."
else
  warn "AVX отсутствует. Будет использован проверенный ClickHouse 24.8.14.39."
fi
if ! grep -qw avx2 <<<"$CPU_FLAGS"; then
  info "AVX2 отсутствует — не используем сборки x86-64-v3."
fi

MEM_KB="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
DISK_KB="$(df -Pk "$(dirname "$INSTALL_DIR")" | awk 'NR==2{print $4}')"
(( MEM_KB >= 3500000 )) || die "Видно только $((MEM_KB/1024)) MiB RAM. Рекомендуется минимум 4 GB."
(( DISK_KB >= 15000000 )) || die "На разделе установки меньше 15 GB свободно."
if command -v systemd-detect-virt >/dev/null 2>&1; then
  VIRT="$(systemd-detect-virt --container 2>/dev/null || true)"
  [[ -z "$VIRT" ]] || warn "Обнаружен контейнер ($VIRT). Для Proxmox LXC включи Nesting и Keyctl."
fi

# ---------- Docker ----------
info "Установка Docker Engine и Compose plugin"
apt-get update
apt-get install -y ca-certificates curl gnupg tar python3 python3-yaml iproute2 apache2-utils
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
ARCH="$(dpkg --print-architecture)"
CODENAME="$VERSION_CODENAME"
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' "$ARCH" "$CODENAME" > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
docker version --format '{{.Server.Version}}' >/dev/null || die "Docker daemon не отвечает. Проверь Docker и настройки LXC."

# ---------- Generate Traefik Basic Auth credentials ----------
info "Подготовка авторизации веб-интерфейса (${#WEB_USERS[@]} пользователей)"
WEB_AUTH_USERS=""
for i in "${!WEB_USERS[@]}"; do
  auth_line="$(htpasswd -niB -C 12 "${WEB_USERS[$i]}" <<< "${WEB_PASSWORDS[$i]}")"
  [[ "$auth_line" == *:* ]] || die "Не удалось сформировать bcrypt-хеш для ${WEB_USERS[$i]}"
  if [[ -n "$WEB_AUTH_USERS" ]]; then WEB_AUTH_USERS+=","; fi
  WEB_AUTH_USERS+="$auth_line"
done
# Compose interprets $ as variable interpolation; double it for literal bcrypt hashes.
WEB_AUTH_COMPOSE="${WEB_AUTH_USERS//\$/\$\$}"

# ---------- Restrict UDP flow source at Docker firewall ----------
if [[ -n "$EXPORTER_IP" ]]; then
  info "Ограничение UDP Flow: разрешён только экспортёр $EXPORTER_IP"
  FIREWALL_SCRIPT="/usr/local/sbin/akvorado-flow-firewall"
  cat > "$FIREWALL_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
EXPORTER_IP='$EXPORTER_IP'
FLOW_PORT='$FLOW_PORT'
if [[ "\$EXPORTER_IP" == *:* ]]; then IPT=ip6tables; else IPT=iptables; fi
command -v "\$IPT" >/dev/null 2>&1 || exit 1
for _ in {1..30}; do
  "\$IPT" -nL DOCKER-USER >/dev/null 2>&1 && break
  sleep 1
done
"\$IPT" -nL DOCKER-USER >/dev/null 2>&1 || exit 1
"\$IPT" -C DOCKER-USER -p udp --dport "\$FLOW_PORT" -s "\$EXPORTER_IP" -j RETURN 2>/dev/null || \
  "\$IPT" -I DOCKER-USER 1 -p udp --dport "\$FLOW_PORT" -s "\$EXPORTER_IP" -j RETURN
"\$IPT" -C DOCKER-USER -p udp --dport "\$FLOW_PORT" -j DROP 2>/dev/null || \
  "\$IPT" -I DOCKER-USER 2 -p udp --dport "\$FLOW_PORT" -j DROP
EOF
  chmod 0750 "$FIREWALL_SCRIPT"
  cat > /etc/systemd/system/akvorado-flow-firewall.service <<EOF
[Unit]
Description=Restrict Akvorado flow input to configured exporter
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=$FIREWALL_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now akvorado-flow-firewall.service
else
  warn "EXPORTER_IP пуст: UDP Flow будет принимать пакеты с любых адресов."
fi

info "Проверка ClickHouse на этом CPU"
docker pull "$CLICKHOUSE_IMAGE"
docker run --rm --entrypoint clickhouse "$CLICKHOUSE_IMAGE" --version
docker run --rm --entrypoint clickhouse "$CLICKHOUSE_IMAGE" local -q 'SELECT 1' | grep -qx '1' ||
  die "ClickHouse не прошёл тест SELECT 1. Установка остановлена."

# ---------- Download pinned Akvorado quickstart ----------
info "Загрузка quickstart Akvorado ${AKVORADO_VERSION}"
mkdir -p "$INSTALL_DIR"
TMP_ARCHIVE="$(mktemp /tmp/akvorado-quickstart.XXXXXX.tar.gz)"
trap 'rm -f "${TMP_ARCHIVE:-}"; rc=$?; if ((rc)); then echo "[ERROR] Установка прервана. Лог: '"$LOG_FILE"'"; fi; exit "$rc"' EXIT
curl -fL --retry 3 --retry-delay 2 \
  "https://github.com/akvorado/akvorado/releases/download/v${AKVORADO_VERSION}/docker-compose-quickstart.tar.gz" \
  -o "$TMP_ARCHIVE"
tar -xzf "$TMP_ARCHIVE" -C "$INSTALL_DIR"
rm -f "$TMP_ARCHIVE"
unset TMP_ARCHIVE
trap - EXIT

COMPOSE_FILE="$(find "$INSTALL_DIR" -maxdepth 4 -type f \( -name docker-compose.yml -o -name compose.yml \) -print -quit)"
VERSIONS_FILE="$(find "$INSTALL_DIR" -maxdepth 4 -type f -name versions.yml -print -quit)"
CONFIG_FILE="$(find "$INSTALL_DIR" -maxdepth 5 -type f -path '*/config/akvorado.yaml' -print -quit)"
INLET_FILE="$(find "$INSTALL_DIR" -maxdepth 5 -type f -path '*/config/inlet.yaml' -print -quit)"
OUTLET_FILE="$(find "$INSTALL_DIR" -maxdepth 5 -type f -path '*/config/outlet.yaml' -print -quit)"
[[ -n "$COMPOSE_FILE" && -n "$VERSIONS_FILE" && -n "$CONFIG_FILE" && -n "$INLET_FILE" && -n "$OUTLET_FILE" ]] ||
  die "В quickstart не найдены необходимые compose/versions/config файлы."

# ---------- Pin compatible images ----------
info "Фиксация проверенных версий образов"
python3 - "$VERSIONS_FILE" "$CLICKHOUSE_IMAGE" "$AKVORADO_VERSION" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s, n = re.subn(r'(?m)^(\s*image:\s*)clickhouse/clickhouse-server:\S+',
               lambda m: m.group(1) + sys.argv[2], s, count=1)
if n != 1:
    raise SystemExit("Не найден clickhouse/clickhouse-server в versions.yml.")
# Preserve the repository/name prefix; replace only the tag. The previous
# implementation accidentally wrote "image: 2026.12.0", which Docker tried
# to pull as a repository named 2026.12.0.
s, n = re.subn(r'(?m)^(\s*image:\s*)((?:quay\.io/)?akvorado/akvorado):\S+',
               lambda m: m.group(1) + m.group(2) + ':' + sys.argv[3], s)
if n < 1:
    raise SystemExit("Не найдена строка image для akvorado/akvorado в versions.yml.")
p.write_text(s)
PY

# ---------- Configure flow listener and SNMP/sampling ----------
info "Настройка inlet.yaml, SNMP community и sampling"
python3 - "$INLET_FILE" "$OUTLET_FILE" "$FLOW_DECODER" "$FLOW_PORT" "$SNMP_COMMUNITY" "$EXPORTER_IP" "$SAMPLING_MODE" "$SAMPLING_RATE" <<'PY'
import pathlib, sys, yaml
inlet_path, outlet_path, decoder, port, community, exporter, mode, rate = sys.argv[1:]
inlet = {
    "flow": {
        "inputs": [{
            "type": "udp",
            "decoder": decoder,
            "listen": f":{port}",
            "workers": 4,
            "receive-buffer": 212992,
        }]
    }
}
# sFlow carries its own agent address, which may differ from the packet source.
# Use the source IP so that it matches EXPORTER_IP (firewall and SNMP).
# IPv4 only: Docker may rewrite IPv6 source addresses.
if decoder == "sflow" and exporter and ":" not in exporter:
    inlet["flow"]["inputs"][0]["use-src-addr-for-exporter-addr"] = True
pathlib.Path(inlet_path).write_text(yaml.safe_dump(inlet, sort_keys=False, allow_unicode=True))

p = pathlib.Path(outlet_path)
outlet = yaml.safe_load(p.read_text()) or {}
if not isinstance(outlet, dict):
    raise SystemExit("outlet.yaml должен содержать YAML mapping.")

metadata = outlet.setdefault("metadata", {})
providers = metadata.setdefault("providers", [])
if not isinstance(providers, list):
    raise SystemExit("metadata.providers должен быть списком.")
providers = [x for x in providers if not (isinstance(x, dict) and x.get("type") == "snmp")]
if community:
    if exporter:
        import ipaddress
        address = ipaddress.ip_address(exporter)
        key = f"{address}/{32 if address.version == 4 else 128}"
    else:
        key = "::/0"
    providers.append({
        "type": "snmp",
        "credentials": {key: {"communities": [community]}},
    })
else:
    # Akvorado drops every flow without exporter/interface metadata,
    # so provide generic static metadata when SNMP is disabled.
    providers.append({
        "type": "static",
        "exporters": {"::/0": {
            "name": "exporter",
            "default": {"name": "unknown", "description": "SNMP disabled", "speed": 1000},
        }},
    })
metadata["providers"] = providers

core = outlet.setdefault("core", {})
if not isinstance(core, dict):
    raise SystemExit("core в outlet.yaml должен быть mapping.")
core.pop("default-sampling-rate", None)
core.pop("override-sampling-rate", None)
if mode == "override":
    core["override-sampling-rate"] = int(rate)
else:
    # Fallback is used only when the exporter does not include sampling information.
    core["default-sampling-rate"] = int(rate)

p.write_text(yaml.safe_dump(outlet, sort_keys=False, allow_unicode=True, width=1000))
PY

# ---------- Retention ----------
info "Настройка хранения: raw ${FLOW_RETENTION_DAYS} дней, агрегаты 90 дней"
RAW_TTL_HOURS=$((FLOW_RETENTION_DAYS * 24))
python3 - "$CONFIG_FILE" "$RAW_TTL_HOURS" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
raw_ttl_hours = int(sys.argv[2])
s = p.read_text()
block = f"""clickhouse:
  resolutions:
    - interval: 0
      ttl: {raw_ttl_hours}h
    - interval: 1m
      ttl: 2160h
    - interval: 5m
      ttl: 2160h
    - interval: 1h
      ttl: 2160h
"""
if re.search(r'(?m)^clickhouse:\s*$', s):
    if re.search(r'(?ms)^clickhouse:\s*\n(?:[ \t].*\n)*?[ \t]+resolutions:', s):
        raise SystemExit("В quickstart уже есть clickhouse.resolutions; не меняю автоматически.")
    s = re.sub(r'(?m)^clickhouse:\s*$',
               lambda m: m.group(0) + "\n" + "\n".join(block.splitlines()[1:]),
               s, count=1)
else:
    raise SystemExit("Не найден верхнеуровневый clickhouse: в akvorado.yaml.")
p.write_text(s)
PY

# ---------- Publish selected UDP port ----------
info "Настройка публикации UDP порта в Docker Compose"
python3 - "$COMPOSE_FILE" "$BIND_IP" "$FLOW_PORT" "$WEB_AUTH_COMPOSE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
# Quickstart publishes the standard flow ports. Keep only the selected host mapping.
for old in (2055, 4739, 6343):
    s = re.sub(r'(?m)^[ \t]*-[ \t]*' + str(old) + r':' + str(old) + r'/udp[ \t]*\n', '', s)
needle = re.compile(r'(?m)^([ \t]*)ports:[ \t]*$')
matches = list(needle.finditer(s))
if not matches:
    raise SystemExit("В compose не найден блок ports:.")
# The flow listener belongs to akvorado-inlet. Find its service block.
service = re.search(r'(?m)^  akvorado-inlet:[ \t]*\n', s)
if not service:
    raise SystemExit("Не найден сервис akvorado-inlet в compose.")
next_service = re.search(r'(?m)^  [A-Za-z0-9_.-]+:[ \t]*$', s[service.end():])
end = service.end() + next_service.start() if next_service else len(s)
section = s[service.start():end]
port_match = re.search(r'(?m)^([ \t]*)ports:[ \t]*$', section)
if not port_match:
    raise SystemExit("В сервисе akvorado-inlet не найден ports:.")
indent = port_match.group(1) + "  "
bind_ip = sys.argv[2]
if ":" in bind_ip:
    bind_ip = f"[{bind_ip}]"
mapping = f'{indent}- "{bind_ip}:{sys.argv[3]}:{sys.argv[3]}/udp"\n'
insert_at = service.start() + port_match.end()
s = s[:insert_at] + "\n" + mapping.rstrip("\n") + s[insert_at:]
# Protect the public console router with Traefik Basic Auth.
import yaml
compose = yaml.safe_load(s)
services = compose.get("services", {})
console = services.get("akvorado-console")
if not isinstance(console, dict):
    raise SystemExit("Не найден сервис akvorado-console для настройки Basic Auth.")
labels = console.setdefault("labels", [])
if isinstance(labels, dict):
    labels = [f"{k}={v}" for k, v in labels.items()]
labels = [x for x in labels if not (isinstance(x, str) and (
    x.startswith("traefik.http.routers.akvorado-console.middlewares=") or
    x.startswith("traefik.http.routers.akvorado-console-metrics.middlewares=") or
    x.startswith("traefik.http.middlewares.akvorado-auth.basicauth.") or
    x.startswith("traefik.http.middlewares.console-auth.")
))]
labels.append("traefik.http.middlewares.akvorado-auth.basicauth.users=" + sys.argv[4])
# Pass the authenticated Basic Auth login to Akvorado as Remote-User.
# This keeps individual identities instead of mapping every login to "alfred".
labels.append("traefik.http.middlewares.akvorado-auth.basicauth.headerField=Remote-User")
console["labels"] = labels

# Protect the entire public Traefik entrypoint, not just the main Console route.
# This also covers Kafka UI, Traefik dashboard, and public metrics routers.
traefik = services.get("traefik")
if not isinstance(traefik, dict):
    raise SystemExit("Не найден сервис traefik для включения общей защиты.")
env = traefik.setdefault("environment", {})
if isinstance(env, list):
    converted = {}
    for item in env:
        if isinstance(item, str) and "=" in item:
            k, v = item.split("=", 1)
            converted[k] = v
        elif isinstance(item, str):
            converted[item] = None
    env = converted
traefik["environment"] = env
env["TRAEFIK_ENTRYPOINTS_public_HTTP_MIDDLEWARES"] = "compress@docker,akvorado-auth@docker"
p.write_text(yaml.safe_dump(compose, sort_keys=False, allow_unicode=True))
PY

# ---------- Validate and start ----------
COMPOSE_DIR="$(dirname "$COMPOSE_FILE")"
COMPOSE_BASENAME="$(basename "$COMPOSE_FILE")"
cd "$COMPOSE_DIR"

info "Проверка Docker Compose"
docker compose -f "$COMPOSE_BASENAME" config -q

# Fail before pulling if the Akvorado image reference was damaged.
AKVORADO_IMAGE_REF="quay.io/akvorado/akvorado:${AKVORADO_VERSION}"
COMPOSE_IMAGES="$(docker compose -f "$COMPOSE_BASENAME" config --images)"
if ! grep -Fxq "$AKVORADO_IMAGE_REF" <<<"$COMPOSE_IMAGES"; then
  printf '%s\n' "$COMPOSE_IMAGES" >&2
  die "В итоговом Compose отсутствует ожидаемый образ $AKVORADO_IMAGE_REF. Образы не загружались."
fi
if grep -Fxq "$AKVORADO_VERSION" <<<"$COMPOSE_IMAGES"; then
  die "Обнаружена ошибочная ссылка на образ '$AKVORADO_VERSION'. Исправь versions.yml."
fi
info "Образы Compose проверены; Akvorado: $AKVORADO_IMAGE_REF"

info "Загрузка образов"
docker compose -f "$COMPOSE_BASENAME" pull

info "Проверка конфигурации Akvorado"
docker compose -f "$COMPOSE_BASENAME" run --rm --no-deps akvorado-orchestrator \
  orchestrator --check --dump /etc/akvorado/akvorado.yaml >/dev/null

info "Запуск Akvorado и ожидание healthchecks (до 10 минут)"
docker compose -f "$COMPOSE_BASENAME" up -d --wait --wait-timeout 600

# ---------- GeoIP (IPinfo): страны и номера AS ----------
# Сервис geoip описан в docker-compose-ipinfo.yml; в основной compose-файл он не входит.
info "Подключение GeoIP (базы IPinfo: страны и AS)"
GEOIP_STATUS="не подключён"
GEOIP_FILE="docker-compose-ipinfo.yml"
if [[ -f "$GEOIP_FILE" ]]; then
  GEOIP_COMPOSE=(docker compose -p "$(basename "$COMPOSE_DIR")" -f "$COMPOSE_BASENAME" -f "$GEOIP_FILE")
  if "${GEOIP_COMPOSE[@]}" up -d --wait --wait-timeout 180 geoip; then
    GEOIP_STATUS="подключён (IPinfo, обновление раз в 48 часов)"
  else
    warn "Базы GeoIP ещё не скачались. Продолжаю: проверь позже командой 'docker compose logs geoip'."
    GEOIP_STATUS="запущен, базы ещё скачиваются"
  fi
  # Outlet читает базы при старте.
  "${GEOIP_COMPOSE[@]}" restart akvorado-outlet ||
    warn "Не удалось перезапустить akvorado-outlet; выполни это вручную после загрузки баз."
else
  warn "Не найден $GEOIP_FILE: GeoIP не подключён."
fi

info "Итоговый статус контейнеров"
docker compose -f "$COMPOSE_BASENAME" ps

echo
echo "============================================================"
echo "Akvorado ${AKVORADO_VERSION}: установка завершена."
echo "Web UI:          http://${BIND_IP}:8081/"
echo "Web users:       ${WEB_USERS[*]}"
echo "Web auth:        Traefik Basic Auth (bcrypt, individual accounts)"
echo "Web passwords:   введены при установке; нигде в лог не записываются"
echo "Flow firewall:  ${EXPORTER_IP:-all sources}"
echo "Flow listener:   ${FLOW_KIND} UDP ${BIND_IP}:${FLOW_PORT}"
echo "Exporter:        ${EXPORTER_IP:-не ограничен}"
echo "SNMP:            $([[ -n "${SNMP_COMMUNITY:-}" ]] && echo "SNMPv2c настроен" || echo "отключён")"
echo "Sampling:        ${SAMPLING_MODE} = ${SAMPLING_RATE}"
echo "GeoIP:           ${GEOIP_STATUS}"
echo "ClickHouse:      ${CLICKHOUSE_IMAGE}"
echo "Raw retention:   ${FLOW_RETENTION_DAYS} дней"
echo "Aggregates:      1m/5m/1h — 90 дней"
if [[ "$FLOW_KIND" == "netflow" ]]; then
  echo "NetFlow version:  v${NETFLOW_VERSION} (автоопределение декодером)"
fi
echo "Install dir:     ${INSTALL_DIR}"
echo "Пользователи:    sudo akvorado-manage (при другом каталоге: sudo INSTALL_DIR=${INSTALL_DIR} akvorado-manage)"
echo "Compose dir:     ${COMPOSE_DIR}"
echo "Log:             ${LOG_FILE}"
echo
echo "Проверка потока:"
echo "  cd ${COMPOSE_DIR}"
echo "  docker compose ps"
echo "  docker compose logs --tail=100 akvorado-inlet akvorado-outlet"
echo "  docker compose exec clickhouse clickhouse-client --query 'SELECT count() FROM default.flows'"
echo "============================================================"
}

# Используем тот же проект и те же compose-файлы, с которыми запущен стек.
# Результат: глобальный массив COMPOSE.
detect_compose() {
  local file="${1:-docker-compose.yml}" cid project files f
  local -a list
  COMPOSE=(docker compose -f "$file")
  cid="$(docker ps -aq --filter label=com.docker.compose.service=akvorado-console | head -n1)"
  if [[ -n "$cid" ]]; then
    project="$(docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.project"}}')"
    files="$(docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}')"
    if [[ -n "$project" && -n "$files" ]]; then
      COMPOSE=(docker compose -p "$project")
      IFS=, read -r -a list <<< "$files"
      for f in "${list[@]}"; do COMPOSE+=(-f "$f"); done
    fi
  fi
}

# =============== Управление пользователями ===============
do_users() {
local action="$1" user="${2:-}"
# INSTALL_DIR можно задать через окружение.
local COMPOSE_DIR="${INSTALL_DIR:-$DEFAULT_INSTALL_DIR}/docker" FILE="docker-compose.yml"
local KEY="traefik.http.middlewares.akvorado-auth.basicauth.users="
case "$action" in
  list) ;;
  enable|add|passwd|del) [[ "$user" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die "Логин: латинские буквы, цифры, . _ - (до 32 символов)." ;;
  *) usage; return 1 ;;
esac
cd "$COMPOSE_DIR" 2>/dev/null || die "Нет каталога $COMPOSE_DIR"
[[ -w "$FILE" ]] || die "Нет доступа на запись к $FILE. Запусти через sudo."

detect_compose "$FILE"

# Читает и изменяет только метку с пользователями; $ в хешах удваивается для Compose.
edit() {
  python3 - "$FILE" "$KEY" "$@" <<'PY'
import sys, yaml
path, key, action, user, line = (sys.argv[1:] + ["", ""])[:5]
with open(path) as f:
    compose = yaml.safe_load(f)
console = compose["services"]["akvorado-console"]
labels = console.get("labels") or []
if isinstance(labels, dict):  # Compose допускает и mapping, и список
    labels = [f"{k}={v}" for k, v in labels.items()]
    console["labels"] = labels
idx = next((i for i, x in enumerate(labels) if x.startswith(key)), None)
if action in ("enable", "check-enable"):
    if idx is not None:
        raise SystemExit("[ERROR] Авторизация уже включена: используй add или passwd.")
    if action == "check-enable":
        sys.exit()
    # Убираем quickstart-заглушку, которая всех пускает как alfred.
    labels = [x for x in labels if not x.startswith((
        "traefik.http.routers.akvorado-console.middlewares=",
        "traefik.http.middlewares.console-auth."))]
    labels.append(key + user + ":" + line.split(":", 1)[1].replace("$", "$$"))
    labels.append("traefik.http.middlewares.akvorado-auth.basicauth.headerField=Remote-User")
    console["labels"] = labels
    traefik = compose["services"]["traefik"]
    env = traefik.get("environment") or {}
    if isinstance(env, list):
        env = dict((x.split("=", 1) + [None])[:2] for x in env)
    env["TRAEFIK_ENTRYPOINTS_public_HTTP_MIDDLEWARES"] = "compress@docker,akvorado-auth@docker"
    traefik["environment"] = env
    with open(path, "w") as f:
        yaml.safe_dump(compose, f, sort_keys=False, allow_unicode=True)
    sys.exit()
if idx is None:
    raise SystemExit(f"[ERROR] В {path} нет метки {key[:-1]}: авторизация не включена. Выполни: enable ЛОГИН")
users = dict(u.split(":", 1) for u in labels[idx][len(key):].split(",") if u)
if action == "list":
    print("\n".join(users)); sys.exit()
if action in ("add", "check-add") and user in users:
    raise SystemExit(f"[ERROR] Пользователь {user} уже есть.")
if action in ("passwd", "del", "check-passwd") and user not in users:
    raise SystemExit(f"[ERROR] Пользователь {user} не найден.")
if action.startswith("check-"):
    sys.exit()
if action == "del":
    if len(users) == 1:
        raise SystemExit("[ERROR] Нельзя удалить последнего пользователя.")
    del users[user]
else:
    users[user] = line.split(":", 1)[1].replace("$", "$$")
labels[idx] = key + ",".join(f"{k}:{v}" for k, v in users.items())
with open(path, "w") as f:
    yaml.safe_dump(compose, f, sort_keys=False, allow_unicode=True)
PY
}

if [[ "$action" == list ]]; then edit list; return 0; fi

line=""
if [[ "$action" != del ]]; then
  command -v htpasswd >/dev/null || die "Нет htpasswd: apt-get install apache2-utils"
  edit "check-$action" "$user"
  IFS= read -r -s -p "Новый пароль для $user: " p1; echo
  IFS= read -r -s -p "Повтори пароль: " p2; echo
  [[ "$p1" == "$p2" ]] || die "Пароли не совпадают."
  bytes="$(printf '%s' "$p1" | wc -c)"
  (( bytes >= 1 && bytes <= 72 )) || die "Пароль не должен быть пустым или длиннее 72 байт."
  line="$(htpasswd -niB -C 12 "$user" <<< "$p1")"
fi

backup="$FILE.bak"
cp -p "$FILE" "$backup"
edit "$action" "$user" "$line"
services=(akvorado-console)
[[ "$action" == enable ]] && services+=(traefik)
if ! "${COMPOSE[@]}" config -q; then
  cp -p "$backup" "$FILE"; die "Compose не прошёл проверку, изменения отменены."
fi
if ! "${COMPOSE[@]}" up -d --no-deps "${services[@]}"; then
  cp -p "$backup" "$FILE"; die "Не удалось перезапустить контейнеры, файл восстановлен из копии."
fi
echo "Готово. Копия прежнего файла: $COMPOSE_DIR/$backup"

if [[ "$action" == enable ]]; then
  code=000
  for _ in {1..30}; do
    code="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' http://127.0.0.1:8081/ || true)"
    [[ "$code" == 401 ]] && break
    sleep 2
  done
  [[ "$code" == 401 ]] || die "Порт 8081 отвечает $code вместо 401: авторизация не подтверждена."
  echo "Проверка пройдена: без пароля порт 8081 отвечает 401."
fi
}

# =============== Данные в ClickHouse ===============
# Таблицы потоков: сырые (flows) и агрегаты 1m/5m/1h.
readonly FLOW_TABLES_SQL="'flows','flows_1m0s','flows_5m0s','flows_1h0m0s'"

ch_prepare() {
  local dir="${INSTALL_DIR:-$DEFAULT_INSTALL_DIR}/docker"
  cd "$dir" 2>/dev/null || die "Нет каталога $dir"
  detect_compose docker-compose.yml
  mapfile -t TABLES < <(ch --query "SELECT name FROM system.tables WHERE database = currentDatabase() AND name IN ($FLOW_TABLES_SQL) ORDER BY name")
  (( ${#TABLES[@]} )) || die "Таблицы потоков не найдены: ClickHouse запущен?"
}
ch() { "${COMPOSE[@]}" exec -T clickhouse clickhouse-client "$@"; }

do_data() {
  local t q=""
  ch_prepare
  for t in "${TABLES[@]}"; do
    [[ -z "$q" ]] || q+=" UNION ALL "
    q+="SELECT '$t' AS table, count() AS rows, toString(toTimeZone(min(TimeReceived), 'UTC')) AS first_utc, toString(toTimeZone(max(TimeReceived), 'UTC')) AS last_utc FROM $t"
  done
  echo "Содержимое таблиц (время в UTC):"
  ch --format PrettyCompactMonoBlock --query "$q ORDER BY table"
  echo
  echo "Занимаемое место:"
  ch --format PrettyCompactMonoBlock --query "SELECT table, formatReadableSize(sum(bytes_on_disk)) AS size FROM system.parts WHERE active AND database = currentDatabase() AND table IN ($FLOW_TABLES_SQL) GROUP BY table ORDER BY table"
}

# purge "ОТ" "ДО"  — время в UTC, формат YYYY-MM-DD HH:MM:SS; "ДО" не включается.
# purge all        — удалить вообще все данные потоков.
do_purge() {
  local from="${1:-}" to="${2:-}" t n total=0 cond answer
  local re='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
  if [[ "$from" != all ]]; then
    [[ "$from" =~ $re && "$to" =~ $re ]] ||
      die "Использование: purge \"YYYY-MM-DD HH:MM:SS\" \"YYYY-MM-DD HH:MM:SS\" (время UTC) или purge all"
    local f_ts t_ts
    f_ts="$(date -u -d "$from" +%s 2>/dev/null)" || die "Некорректная дата: $from"
    t_ts="$(date -u -d "$to" +%s 2>/dev/null)" || die "Некорректная дата: $to"
    (( f_ts < t_ts )) || die "Начало периода должно быть раньше конца."
    cond="TimeReceived >= toDateTime('$from', 'UTC') AND TimeReceived < toDateTime('$to', 'UTC')"
  else
    cond="1"
  fi
  ch_prepare

  echo "Будут удалены записи (UTC: ${from/all/все} — ${to:-все}):"
  for t in "${TABLES[@]}"; do
    n="$(ch --query "SELECT count() FROM $t WHERE $cond")"
    printf '  %-14s %s\n' "$t" "$n"
    total=$((total + n))
  done
  (( total > 0 )) || { echo "В этом периоде данных нет."; return 0; }

  if [[ "$from" == all ]]; then
    read -r -p "ВСЕ данные потоков будут удалены безвозвратно. Для подтверждения введи DELETE: " answer || true
    [[ "$answer" == DELETE ]] || die "Отменено."
    for t in "${TABLES[@]}"; do ch --query "TRUNCATE TABLE $t"; done
  else
    read -r -p "Удалить безвозвратно? Для подтверждения введи yes: " answer || true
    [[ "$answer" == yes ]] || die "Отменено."
    info "Удаление может занять несколько минут (ClickHouse переписывает части данных)."
    for t in "${TABLES[@]}"; do
      ch --mutations_sync=2 --query "ALTER TABLE $t DELETE WHERE $cond"
    done
  fi
  info "Готово."
}

# ====================== Меню и запуск ======================
usage() {
  echo "Использование: sudo bash $SELF [install | list | enable ЛОГИН | add ЛОГИН | passwd ЛОГИН | del ЛОГИН | data | purge ОТ ДО | purge all]"
}

# Сохраняет копию скрипта, чтобы дальше запускать просто: sudo akvorado-manage
save_self() {
  [[ "$SELF" == "$MANAGE_PATH" ]] && return 0
  if install -m 0750 "$SELF" "$MANAGE_PATH"; then
    info "Для управления в дальнейшем: sudo akvorado-manage"
  else
    warn "Не удалось скопировать скрипт в $MANAGE_PATH"
  fi
}

menu() {
  local choice action login to
  while true; do
    echo
    echo "=== Akvorado ==="
    echo "  1) Установить Akvorado"
    echo "  2) Список пользователей"
    echo "  3) Добавить пользователя"
    echo "  4) Сменить пароль"
    echo "  5) Удалить пользователя"
    echo "  6) Включить пароль на уже установленном Akvorado"
    echo "  7) Состояние данных (объём, период)"
    echo "  8) Удалить данные за период"
    echo "  0) Выход"
    read -r -p "Выбор: " choice || return 0
    case "$choice" in
      1) action=install ;;
      2) action=list ;;
      3) action=add ;;
      4) action=passwd ;;
      5) action=del ;;
      6) action=enable ;;
      7) action=data ;;
      8) action=purge ;;
      0) return 0 ;;
      *) warn "Нет такого пункта."; continue ;;
    esac
    local -a args=()
    case "$action" in
      add|passwd|del|enable) read -r -p "Логин: " login || return 0; args=("$login") ;;
      purge)
        echo "Время в UTC (в веб-интерфейсе оно показывается в вашем часовом поясе)."
        read -r -p "С (YYYY-MM-DD HH:MM:SS) или all для удаления всего: " login || return 0
        if [[ "$login" == all ]]; then args=(all); else
          read -r -p "По (YYYY-MM-DD HH:MM:SS, не включая): " to || return 0
          args=("$login" "$to")
        fi ;;
    esac
    # Отдельный процесс: ошибка действия не закрывает меню, а set -e внутри работает.
    bash "$SELF" "$action" "${args[@]}" || warn "Действие не выполнено."
    if [[ "$action" == install ]]; then return 0; fi
  done
}

main() {
  case "${1:-}" in
    -h|--help|help) usage; return 0 ;;
    ""|install|list|enable|add|passwd|del|data|purge) ;;
    *) usage; return 1 ;;
  esac
  [[ $EUID -eq 0 ]] || die "Запусти от root: sudo bash $SELF"
  case "${1:-}" in
    "") menu ;;
    install) do_install; save_self ;;
    enable) do_users "$@"; save_self ;;
    data) do_data ;;
    purge) shift; do_purge "$@" ;;
    *) do_users "$@" ;;
  esac
}

main "$@"
