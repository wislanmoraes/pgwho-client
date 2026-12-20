#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  pgwho — Instalação inicial
#
#  Uso:
#    curl -fsSL https://raw.githubusercontent.com/wislanmoraes/pgwho-client/main/install.sh | bash
#
#  Perfil (#323): estação (painel só em 127.0.0.1, sem acesso de administrador à
#  máquina) ou servidor (painel pela rede, atualização pela tela). Sem flag:
#  estação num computador pessoal; num Linux, pergunta (padrão estação). Para a
#  equipe: ... | bash -s -- --servidor. Rodar de novo com a outra flag troca o
#  perfil de uma instalação existente, mantendo o banco.
#
#  O script:
#    1. Verifica pré-requisitos (Docker, Docker Compose, curl)
#    2. Cria arquivos no diretório atual  (ou $PGWHO_DIR se definido)
#    3. Baixa docker-compose.client.yml e update.sh
#    4. Coleta configurações interativamente (com padrões inteligentes)
#    5. Baixa as imagens (públicas, sem login) e sobe os containers
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

BASE_URL="https://raw.githubusercontent.com/wislanmoraes/pgwho-client/main"
INSTALL_DIR="${PGWHO_DIR:-${PGWATCH_DIR:-$PWD}}"

# Perfil (#323): --estacao / --servidor, ou PGWHO_PROFILE=estacao|servidor.
# Sem nenhum dos dois, "Onde o pgwho vai rodar" decide (mais abaixo).
STATION=0
PROFILE_CHOSEN=0
case "${PGWHO_PROFILE:-}" in
  estacao)  STATION=1; PROFILE_CHOSEN=1 ;;
  servidor) STATION=0; PROFILE_CHOSEN=1 ;;
esac
for arg in "$@"; do
  case "$arg" in
    --estacao)  STATION=1; PROFILE_CHOSEN=1 ;;
    --servidor) STATION=0; PROFILE_CHOSEN=1 ;;
  esac
done
STATION_COMPOSE="docker-compose.estacao.yml"
STATION_PORT_START=8432

GREEN="\033[0;32m"; YELLOW="\033[1;33m"; RED="\033[0;31m"; CYAN="\033[0;36m"; DIM="\033[2m"; RESET="\033[0m"
info()    { echo -e "${GREEN}[INFO]${RESET}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
section() { echo -e "\n${CYAN}━━━ $* ${RESET}"; }
default() { echo -e "  ${DIM}↳ $*${RESET}"; }

# Verifica se uma porta já está em uso (Docker ou sistema).
# Retorna 0 = livre, 1 = em uso.
# Imprime na stdout quem está usando quando em uso.
# Que certificado um domínio pode ter (HTTPS opcional)?
#   public     resolve para IP público: Let's Encrypt
#   local      nome de rede local (.local, .lan, .internal...) ou que só resolve
#              para IP privado: o Let's Encrypt nunca emite; só certificado
#              próprio, que o navegador avisa até alguém confiar nele
#   unresolved ainda não resolve (DNS novo, ou só no hosts de outra máquina)
domain_kind() {
  local d="$1" ips ip
  case "$d" in
    *.local|*.lan|*.home|*.internal|*.intranet|*.corp|*.localdomain|*.localhost|*.test|*.example|*.invalid|*.home.arpa)
      echo local; return ;;
  esac
  ips=$(getent ahostsv4 "$d" 2>/dev/null | awk '{print $1}' | sort -u || true)
  [[ -z "$ips" ]] && { echo unresolved; return; }
  for ip in $ips; do
    if ! [[ "$ip" =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; then
      echo public; return
    fi
  done
  echo local
}

# IPv4 público numa interface do servidor (VPS sem NAT). Sem consulta externa:
# um servidor atrás de NAT na nuvem não aparece aqui, e o aviso não sai.
has_public_ipv4() {
  command -v ip &>/dev/null || return 1
  ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
    | grep -vE '^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' \
    | grep -q .
}

# IPv4 deste servidor na rota padrão (o que a rede usa para chegar nele); sem o
# comando ip, o primeiro de `hostname -I`. Vazio = não pergunta o HTTPS no IP.
server_ipv4() {
  local a=""
  command -v ip &>/dev/null && a=$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
  [[ -n "$a" ]] || a=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  echo "$a"
}

port_in_use() {
  local port="$1"

  # ── Docker containers ───────────────────────────────────────────────────────
  local docker_hit
  docker_hit=$(docker ps --format '{{.Names}}\t{{.Ports}}' 2>/dev/null \
    | grep -E "(^|[^0-9])${port}->" || true)
  if [[ -n "$docker_hit" ]]; then
    local container
    container=$(echo "$docker_hit" | awk '{print $1}')
    echo -e "  ${RED}✗ Porta ${port} já usada pelo container Docker: ${YELLOW}${container}${RESET}"
    return 1
  fi

  # ── Sistema operacional (ss ou netstat como fallback) ───────────────────────
  local sys_hit=""
  if command -v ss &>/dev/null; then
    sys_hit=$(ss -tlnp 2>/dev/null | grep -E ":${port}\b" | awk '{print $NF}' || true)
  elif [[ "$(uname -s 2>/dev/null)" == "Darwin" ]] && command -v lsof &>/dev/null; then
    # macOS: o netstat não tem -p (estação, #323).
    sys_hit=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)
  elif command -v netstat &>/dev/null; then
    sys_hit=$(netstat -tlnp 2>/dev/null | grep -E ":${port}\b" | awk '{print $NF}' || true)
  fi
  if [[ -n "$sys_hit" ]]; then
    echo -e "  ${RED}✗ Porta ${port} já usada pelo processo: ${YELLOW}${sys_hit}${RESET}"
    return 1
  fi

  return 0
}

# ── Troca de perfil e perguntas do servidor (#323) ──────────────────────────
# Funções usadas pela instalação nova e pela troca de perfil de uma instalação
# existente; testadas em .github/ci/station-tests.sh (o bloco vai até o Banner).

# Tamanhos pequenos de banco e backend: os da estação, e os do servidor numa
# máquina com menos de 6 GB para o Docker. Ficam no .env e sobrevivem às
# atualizações (o update.sh troca o compose, não o .env).
SMALL_KEYS=(DB_CPUS DB_MEMORY DB_SHM_SIZE DB_SHARED_BUFFERS DB_EFFECTIVE_CACHE_SIZE DB_WORK_MEM
  DB_MAINTENANCE_WORK_MEM DB_AUTOVACUUM_WORK_MEM DB_MAX_WAL_SIZE DB_MIN_WAL_SIZE DB_TEMP_FILE_LIMIT
  BACKEND_CPUS BACKEND_MEMORY PGWHO_DB_LOG_MAX_MB)
small_resources_env() {
  cat <<'SMALL'
DB_CPUS=1.0
DB_MEMORY=1536m
DB_SHM_SIZE=256m
DB_SHARED_BUFFERS=256MB
DB_EFFECTIVE_CACHE_SIZE=768MB
DB_WORK_MEM=8MB
DB_MAINTENANCE_WORK_MEM=128MB
DB_AUTOVACUUM_WORK_MEM=64MB
DB_MAX_WAL_SIZE=512MB
DB_MIN_WAL_SIZE=128MB
DB_TEMP_FILE_LIMIT=2GB
BACKEND_CPUS=1.0
BACKEND_MEMORY=1g
PGWHO_DB_LOG_MAX_MB=100
SMALL
}
# O bloco da estação no .env. As linhas de comentário começam com "# [estação]"
# para a troca de perfil saber o que é dela.
station_env() {
  cat <<EOF

# [estação] Perfil estação (#323): o ${STATION_COMPOSE} entra por cima do
# [estação] principal: sem o socket do Docker, sem a raiz/proc/sys do host, sem
# [estação] updater, painel só em 127.0.0.1. Com o COMPOSE_FILE abaixo,
# [estação] \`docker compose up -d\` (sem -f) já aplica os dois.
PGWHO_PROFILE=estacao
COMPOSE_FILE=docker-compose.client.yml:${STATION_COMPOSE}
FRONTEND_BIND=127.0.0.1:
$(small_resources_env)
EOF
}
small_server_env() {
  cat <<EOF

# [recursos pequenos] Máquina com menos de 6 GB para o Docker: banco e backend
# [recursos pequenos] com os tamanhos da estação. Com mais memória, apague estas
# [recursos pequenos] linhas e rode ./update.sh (docs/requisitos.md).
$(small_resources_env)
EOF
}
# Comentários que a troca de perfil remove junto com as chaves que eles explicam.
PROFILE_COMMENTS='^# \[(estação|recursos pequenos)\]|^# ── HTTPS \(Caddy|^# true = certificado próprio do pgwho|^# até alguém confiar nele'

env_value() {  # env_value <CHAVE> <arquivo>
  [[ -f "$2" ]] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" | tail -1 | tr -d "\"' \r"
}
# Remove do .env as linhas das chaves dadas (e os comentários de perfil). O resto
# fica byte a byte, e o arquivo é reescrito no lugar (mantém o chmod 600).
env_drop() {  # env_drop <arquivo> <chave>...
  local f="$1"; shift
  local keys; keys=$(IFS='|'; echo "$*")
  { grep -Ev "^[[:space:]]*(${keys})[[:space:]]*=|${PROFILE_COMMENTS}" "$f" || true; } > "$f.tmp"
  cat "$f.tmp" > "$f"; rm -f "$f.tmp"
}
first_free_port() {  # first_free_port <início> — a primeira livre entre início e início+50
  local candidate
  for candidate in $(seq "$1" $(($1 + 50))); do
    if port_in_use "$candidate" >/dev/null; then echo "$candidate"; return 0; fi
  done
  return 1
}
small_machine() {  # menos de 6 GB para o Docker (o MemTotal fica um pouco abaixo da RAM)
  [[ "${D_MEM_MB:-0}" -gt 0 && "${D_MEM_MB:-0}" -lt 5800 ]]
}

# Perguntas do servidor: domínio (HTTPS) e porta do painel. Define PGWHO_DOMAIN,
# PGWHO_TLS_INTERNAL e FRONTEND_PORT.
ask_server_network() {

  # ── HTTPS (opcional, #269) ───────────────────────────────────────────────
  # Sem HTTPS, senha do login, sessão e senhas das instâncias passam em texto
  # puro pela rede. Com um domínio, o Caddy (serviço `https` do compose) emite
  # e renova o certificado; o painel em HTTP fica só no próprio servidor.
  echo -e "  ${CYAN}[OPCIONAL]${RESET} Domínio para acesso com HTTPS (certificado automático)"
  default "deixe vazio para HTTPS com certificado próprio no IP deste servidor (ou só HTTP)"
  default "com domínio: ele precisa apontar para este servidor, e as portas 80 e 443 ficam com o pgwho"
  PGWHO_DOMAIN=""
  PGWHO_TLS_INTERNAL=false
  while true; do
    read -rp "  PGWHO_DOMAIN [sem HTTPS]: " PGWHO_DOMAIN_INPUT <"${PGWHO_TTY:-/dev/tty}"
    PGWHO_DOMAIN_INPUT=$(echo "${PGWHO_DOMAIN_INPUT:-}" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    PGWHO_DOMAIN_INPUT="${PGWHO_DOMAIN_INPUT#https://}"; PGWHO_DOMAIN_INPUT="${PGWHO_DOMAIN_INPUT#http://}"
    PGWHO_DOMAIN_INPUT="${PGWHO_DOMAIN_INPUT%/}"
    if [[ -z "$PGWHO_DOMAIN_INPUT" ]]; then
      # #565 D1: sem domínio, HTTPS com o certificado próprio do pgwho no IP do
      # servidor, resposta padrão Sim — sem ele, login, sessão e senhas das
      # instâncias passam em texto puro pela rede.
      SERVER_IP=$(server_ipv4)
      [[ -n "$SERVER_IP" ]] || break
      echo ""
      warn "Sem HTTPS, a senha do login, a sessão e as senhas das instâncias passam em"
      warn "texto puro pela rede. Sem domínio, o pgwho pode usar um certificado próprio"
      warn "no IP deste servidor: o navegador mostra \"não seguro\" até você confiar nele"
      warn "(o final da instalação diz como)."
      read -rp "  Usar HTTPS em https://${SERVER_IP} com certificado próprio? [S/n]: " TLS_OK <"${PGWHO_TTY:-/dev/tty}" || TLS_OK=""
      [[ "${TLS_OK:-}" =~ ^[nN] ]] && break
      if port_in_use 80 >/dev/null && port_in_use 443 >/dev/null; then
        PGWHO_DOMAIN="$SERVER_IP"
        PGWHO_TLS_INTERNAL=true
        info "HTTPS em https://${PGWHO_DOMAIN} com certificado próprio do pgwho ✓"
      else
        port_in_use 80 || true; port_in_use 443 || true
        warn "As portas 80 e 443 estão em uso: segue sem HTTPS."
      fi
      break
    fi
    if ! [[ "$PGWHO_DOMAIN_INPUT" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
      error "Informe só o nome, ex.: pgwho.suaempresa.com.br"
      continue
    fi
    PGWHO_TLS_INTERNAL=false
    case "$(domain_kind "$PGWHO_DOMAIN_INPUT")" in
      local)
        echo ""
        warn "${PGWHO_DOMAIN_INPUT} é um nome de rede local (ou só aponta para IP privado):"
        warn "o Let's Encrypt só emite certificado para domínio público que chegue a este"
        warn "servidor pela internet. Aqui, só um certificado próprio do pgwho: o navegador"
        warn "mostra \"não seguro\" até você confiar nele (o final da instalação diz como)."
        read -rp "  Usar HTTPS com o certificado próprio do pgwho? [s/N]: " TLS_OK <"${PGWHO_TTY:-/dev/tty}" || TLS_OK=""
        if [[ ! "${TLS_OK:-}" =~ ^[sS]$ ]]; then
          echo -e "  ${DIM}Informe outro domínio ou deixe vazio para seguir sem HTTPS.${RESET}"
          continue
        fi
        PGWHO_TLS_INTERNAL=true
        ;;
      unresolved)
        echo ""
        warn "${PGWHO_DOMAIN_INPUT} ainda não resolve neste servidor. O certificado só sai quando"
        warn "o DNS apontar para cá e as portas 80 e 443 estiverem acessíveis pela internet."
        read -rp "  Seguir com este domínio mesmo assim? [s/N]: " TLS_OK <"${PGWHO_TTY:-/dev/tty}" || TLS_OK=""
        [[ "${TLS_OK:-}" =~ ^[sS]$ ]] || continue
        ;;
    esac
    if port_in_use 80 >/dev/null && port_in_use 443 >/dev/null; then
      PGWHO_DOMAIN="$PGWHO_DOMAIN_INPUT"
      if [[ "$PGWHO_TLS_INTERNAL" == true ]]; then
        info "HTTPS em https://${PGWHO_DOMAIN} com certificado próprio do pgwho ✓"
      else
        info "HTTPS em https://${PGWHO_DOMAIN} ✓"
      fi
      break
    fi
    port_in_use 80 || true; port_in_use 443 || true
    echo -e "  ${YELLOW}Libere as portas 80 e 443 ou deixe o domínio vazio.${RESET}"
  done
  echo ""

  # ── Porta do painel (com verificação de conflito) ────────────────────────
  PORT_DEFAULT=80
  if [[ -n "$PGWHO_DOMAIN" ]]; then
    PORT_DEFAULT=8080
    echo -e "  ${CYAN}[OPCIONAL]${RESET} Porta do painel em HTTP, só neste servidor (127.0.0.1)"
    default "padrão: 8080 — o acesso de fora é pelo HTTPS"
  else
    echo -e "  ${CYAN}[OPCIONAL]${RESET} Porta do painel web"
    default "padrão: 80 — verificamos se já está em uso antes de continuar"
  fi
  while true; do
    read -rp "  FRONTEND_PORT [${PORT_DEFAULT}]: " FRONTEND_PORT_INPUT <"${PGWHO_TTY:-/dev/tty}"
    FRONTEND_PORT="${FRONTEND_PORT_INPUT:-$PORT_DEFAULT}"
    if [[ -n "$PGWHO_DOMAIN" ]] && [[ "$FRONTEND_PORT" == "80" || "$FRONTEND_PORT" == "443" ]]; then
      echo -e "  ${YELLOW}As portas 80 e 443 ficam com o HTTPS; escolha outra.${RESET}"
      continue
    fi
    if port_in_use "$FRONTEND_PORT"; then
      info "Porta ${FRONTEND_PORT} disponível ✓"
      break
    fi
    echo -e "  ${YELLOW}Escolha outra porta ou resolva o conflito antes de continuar.${RESET}"
  done
  echo ""

}

# Estação → servidor e servidor → estação, sem tocar no volume do banco nem nos
# segredos do .env (DB_PASSWORD, SECRET_KEY, PGWHO_ENCRYPTION_KEY,
# PGWHO_INSTALLATION_ID — a licença está presa a ela —, PGWHO_ADMIN_PASSWORD).
# Quem chama roda o update.sh depois.
switch_to_station() {
  local port
  port=$(first_free_port "$STATION_PORT_START") || {
    error "Nenhuma porta livre entre ${STATION_PORT_START} e $((STATION_PORT_START + 50))."; return 1; }
  # Na estação o updater e o https ficam num profile desligado, e um `down` ou
  # `up --remove-orphans` não remove container de serviço desligado: sem isto o
  # updater seguiria rodando com o socket do Docker.
  docker compose -f docker-compose.client.yml rm -sf updater https
  env_drop .env PGWHO_PROFILE COMPOSE_FILE FRONTEND_BIND FRONTEND_PORT COMPOSE_PROFILES \
    PGWHO_DOMAIN PGWHO_TLS_INTERNAL PGWHO_PUBLIC_URL "${SMALL_KEYS[@]}"
  { echo ""; echo "FRONTEND_PORT=${port}"; station_env; } >> .env
  info "Painel em 127.0.0.1:${port} ✓"
}
switch_to_server() {
  ask_server_network
  env_drop .env PGWHO_PROFILE COMPOSE_FILE FRONTEND_BIND FRONTEND_PORT COMPOSE_PROFILES \
    PGWHO_DOMAIN PGWHO_TLS_INTERNAL PGWHO_PUBLIC_URL "${SMALL_KEYS[@]}"
  { echo ""; echo "FRONTEND_PORT=${FRONTEND_PORT}"; https_env; } >> .env
  if small_machine; then
    small_server_env >> .env
    info "Máquina com $(( D_MEM_MB / 1024 )) GB para o Docker: banco e backend com os tamanhos pequenos ✓"
  fi
}
https_env() {
  [[ -n "${PGWHO_DOMAIN:-}" ]] || return 0
  cat <<EOF

# ── HTTPS (Caddy, certificado automático) ─────────────────────────────────────
COMPOSE_PROFILES=https
PGWHO_DOMAIN=${PGWHO_DOMAIN}
# true = certificado próprio do pgwho (domínio de rede local; o navegador avisa
# até alguém confiar nele). false = Let's Encrypt.
PGWHO_TLS_INTERNAL=${PGWHO_TLS_INTERNAL}
FRONTEND_BIND=127.0.0.1:
PGWHO_PUBLIC_URL=https://${PGWHO_DOMAIN}
EOF
}

# ── Banner ────────────────────────────────────────────────────────────────────

echo -e "${CYAN}"
echo "  ██████╗  ██████╗ ██╗    ██╗██╗  ██╗ ██████╗ "
echo "  ██╔══██╗██╔════╝ ██║    ██║██║  ██║██╔═══██╗"
echo "  ██████╔╝██║  ███╗██║ █╗ ██║███████║██║   ██║"
echo "  ██╔═══╝ ██║   ██║██║███╗██║██╔══██║██║   ██║"
echo "  ██║     ╚██████╔╝╚███╔███╔╝██║  ██║╚██████╔╝"
echo "  ╚═╝      ╚═════╝  ╚══╝╚══╝ ╚═╝  ╚═╝ ╚═════╝ "
echo -e "${RESET}"
echo -e "  Instalação inicial — PostgreSQL Monitoring with AI\n"

# ── Pré-requisitos ────────────────────────────────────────────────────────────

section "Verificando pré-requisitos"

for cmd in docker curl openssl; do
  if ! command -v "$cmd" &>/dev/null; then
    error "$cmd não encontrado. Instale antes de continuar."
    exit 1
  fi
  info "$cmd ✓"
done

if ! docker compose version &>/dev/null; then
  error "Docker Compose plugin não encontrado. Execute: apt install docker-compose-plugin"
  exit 1
fi
info "docker compose ✓"

if ! docker info &>/dev/null; then
  error "Docker daemon não está rodando ou seu usuário não tem permissão."
  error "Execute: systemctl start docker  (ou adicione seu usuário ao grupo docker)"
  exit 1
fi
info "docker daemon ✓"

# Docker Desktop (Windows/WSL, macOS): o daemon roda numa VM própria. A raiz
# dela não aceita a montagem rslave; o update.sh grava
# PGWHO_HOST_ROOT_MOUNT_OPTS=ro no .env e a checagem abaixo não se aplica
# (no WSL o mountinfo do shell é o da distro, não o da VM do Docker). Issue #248.
DOCKER_OS=$(docker info --format '{{.OperatingSystem}}' 2>/dev/null || true)
[[ "$DOCKER_OS" == *"Docker Desktop"* ]] && info "Docker Desktop ✓"

# Quanto o Docker pode usar (no Docker Desktop, o limite da VM; no Linux, a
# máquina). Substituível só nos testes.
D_CPUS="${PGWHO_DOCKER_CPUS:-$(docker info --format '{{.NCPU}}' 2>/dev/null || echo 0)}"
D_MEM_MB="${PGWHO_DOCKER_MEM_MB:-$(( $(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0) / 1024 / 1024 ))}"
D_MEM_GB=$(( (D_MEM_MB + 512) / 1024 ))

# ── Onde o pgwho vai rodar (#323) ─────────────────────────────────────────────
# Antes do download e da checagem do Compose: a estação baixa mais um arquivo e
# exige o Compose 2.24. Quem decide, nesta ordem:
#   1. --estacao / --servidor / PGWHO_PROFILE;
#   2. a instalação que já existe nesta pasta (sem flag, o perfil nunca muda);
#   3. computador pessoal (macOS, Docker Desktop, OrbStack, WSL): estação, sem
#      pergunta;
#   4. outro Linux: pergunta como o painel vai ser aberto, com estação como
#      padrão — errar para estação não abre nada na rede e o fim da instalação
#      mostra o túnel e a troca; errar para servidor exporia o painel e o host
#      sem ninguém perceber. Sem terminal, estação.
personal_computer() {
  [[ "${PGWHO_UNAME:-$(uname -s 2>/dev/null)}" == "Darwin" ]] && return 0
  [[ "${DOCKER_OS:-}" == *"Docker Desktop"* || "${DOCKER_OS:-}" == *"OrbStack"* ]] && return 0
  grep -qi microsoft "${PGWHO_PROC_VERSION:-/proc/version}" 2>/dev/null && return 0   # WSL
  return 1
}
EXISTING_PROFILE=""
if [[ -f "$INSTALL_DIR/.env" ]]; then
  if [[ "$(env_value PGWHO_PROFILE "$INSTALL_DIR/.env" | tr 'A-Z' 'a-z')" == "estacao" ]]; then
    EXISTING_PROFILE=estacao
  else
    EXISTING_PROFILE=servidor
  fi
fi
if [[ "$PROFILE_CHOSEN" == 1 ]]; then
  :
elif [[ -n "$EXISTING_PROFILE" ]]; then
  if [[ "$EXISTING_PROFILE" == estacao ]]; then STATION=1; else STATION=0; fi
elif personal_computer; then
  STATION=1
  section "Onde o pgwho vai rodar"
  echo -e "  Computador pessoal (${DOCKER_OS:-$(uname -s 2>/dev/null)}): instalando para uso só neste computador."
  default "para a equipe abrir pela rede, instale como servidor: curl ... | bash -s -- --servidor"
else
  section "Como você vai abrir o painel do pgwho?"
  echo -e "  ${CYAN}[1]${RESET} Só nesta máquina  ${DIM}— recomendado${RESET}"
  echo -e "      ${DIM}o painel responde só em 127.0.0.1; leve (2 CPUs, 4 GB), sem acesso de${RESET}"
  echo -e "      ${DIM}administrador à máquina. Numa máquina remota, abra por túnel SSH: o fim${RESET}"
  echo -e "      ${DIM}da instalação mostra o comando.${RESET}"
  echo -e "  ${CYAN}[2]${RESET} De outros computadores, pela rede"
  echo -e "      ${DIM}painel no IP ou num domínio com HTTPS, atualização pela tela, leitura do${RESET}"
  echo -e "      ${DIM}servidor. Recomendado: 6 CPUs e 12 GB (esta máquina: ${D_CPUS} CPUs, ${D_MEM_GB} GB).${RESET}"
  echo ""
  echo -e "  ${DIM}A edição (Pessoal, Pro, Enterprise) não depende desta escolha.${RESET}"
  echo -e "  ${DIM}Sem pergunta: curl ... | bash -s -- --estacao  (ou --servidor)${RESET}"
  PROFILE_CHOICE=""
  read -rp "  Escolha [1]: " PROFILE_CHOICE 2>/dev/null <"${PGWHO_TTY:-/dev/tty}" || PROFILE_CHOICE=""
  if [[ "${PROFILE_CHOICE:-1}" == "2" ]]; then STATION=0; else STATION=1; fi
fi
if [[ "$STATION" == 1 ]]; then
  info "Instalação de estação (painel só nesta máquina) ✓"
else
  # Requisitos recomendados (docs/requisitos.md): só avisa, nunca interrompe.
  # O MemTotal do Docker fica um pouco abaixo da RAM: 11 GB passa por 12.
  if [[ "$D_CPUS" -gt 0 && "$D_CPUS" -lt 6 ]] || [[ "$D_MEM_MB" -gt 0 && "$D_MEM_GB" -lt 11 ]]; then
    warn "Servidor com ${D_CPUS} CPU(s) e ${D_MEM_GB} GB: o recomendado é 6 CPUs e 12 GB."
    warn "O pgwho funciona, mas pode ficar lento com muitas instâncias monitoradas."
  fi
fi

# Estação: o docker-compose.estacao.yml usa !override/!reset (Compose 2.24+).
# Com um Compose mais velho ele não seria lido — recusa antes, com o caminho.
if [[ "$STATION" == 1 ]]; then
  CV=$(docker compose version --short 2>/dev/null | sed 's/^v//')
  CV_MAJ=${CV%%.*}; CV_MIN=${CV#*.}; CV_MIN=${CV_MIN%%.*}
  if ! [[ "$CV_MAJ" =~ ^[0-9]+$ && "$CV_MIN" =~ ^[0-9]+$ ]] || (( CV_MAJ < 2 || (CV_MAJ == 2 && CV_MIN < 24) )); then
    error "A instalação de estação precisa do Docker Compose 2.24 ou mais novo (este: ${CV:-?})."
    error "Atualize o Docker Desktop, ou no Linux o pacote docker-compose-plugin do repositório oficial do Docker."
    exit 1
  fi
  info "docker compose ${CV} (estação) ✓"
fi


# Estação: o que importa é o que o Docker pode usar (no Docker Desktop, o limite
# da VM), não a máquina. Só avisa.
if [[ "$STATION" == 1 ]]; then
  if [[ "${D_CPUS:-0}" -gt 0 && "$D_CPUS" -lt 2 ]] || [[ "${D_MEM_MB:-0}" -gt 0 && "$D_MEM_GB" -lt 4 ]]; then
    warn "O Docker pode usar ${D_CPUS} CPU(s) e ${D_MEM_GB} GB: a estação precisa de 2 CPUs e 4 GB."
    personal_computer && warn "No Docker Desktop: Settings › Resources."
  fi
fi


# A raiz (/) do servidor precisa ser montagem compartilhada: o backend monta o
# / do servidor com propagação rslave (System Health) e, sem isso, não sobe.
# Systemd já deixa assim; sem systemd, falta um comando antes de instalar.
MOUNTINFO="${PGWHO_MOUNTINFO:-/proc/self/mountinfo}"   # substituível só nos testes
if [[ "${STATION:-0}" != 1 && "${DOCKER_OS:-}" != *"Docker Desktop"* && -r "$MOUNTINFO" ]] && \
   ! awk '$5 == "/" { if ($0 ~ / shared:[0-9]+/) ok = 1 } END { exit ok ? 0 : 1 }' "$MOUNTINFO"; then
  error "A raiz (/) do servidor não é uma montagem compartilhada: o backend do pgwho não subiria."
  error "Rode como root:  mount --make-rshared /"
  error "e deixe isso no boot do servidor (sistemas com systemd já fazem isso). Depois rode o instalador de novo."
  exit 1
fi
[[ "${STATION:-0}" == 1 ]] || info "montagem da raiz compartilhada ✓"

# ── Diretório de instalação ───────────────────────────────────────────────────

section "Preparando diretório"

# WSL: o /mnt/c, /mnt/d... é o disco do Windows. Lá o `chmod 600 .env` não tem
# efeito (senha e tokens ficariam legíveis) e o updater monta .env, update.sh e
# o compose através da ponte Windows↔Linux. Quem abre o WSL pelo cmd cai em
# /mnt/c/WINDOWS/system32 e instalaria ali. Issue #248.
PROC_VERSION="${PGWHO_PROC_VERSION:-/proc/version}"   # substituível só nos testes
if [[ "$INSTALL_DIR" == /mnt/[a-zA-Z]/* || "$INSTALL_DIR" == /mnt/[a-zA-Z] ]] && \
   grep -qi microsoft "$PROC_VERSION" 2>/dev/null; then
  error "O diretório de instalação está no disco do Windows: $INSTALL_DIR"
  error "Instale dentro do WSL, por exemplo:"
  error "  mkdir -p ~/pgwho && cd ~/pgwho && curl -fsSL $BASE_URL/install.sh | bash"
  exit 1
fi

mkdir -p "$INSTALL_DIR"
cd "$INSTALL_DIR"
info "Diretório: $INSTALL_DIR"

# ── Baixar arquivos base ──────────────────────────────────────────────────────

section "Baixando arquivos"

curl -fsSL "$BASE_URL/docker-compose.client.yml" -o docker-compose.client.yml
info "docker-compose.client.yml ✓"

curl -fsSL "$BASE_URL/update.sh" -o update.sh
chmod +x update.sh
info "update.sh ✓"

if [[ "$STATION" == 1 ]]; then
  curl -fsSL "$BASE_URL/$STATION_COMPOSE" -o "$STATION_COMPOSE"
  info "$STATION_COMPOSE ✓"
fi

# ── Trocar o perfil de uma instalação existente (#323) ───────────────────────
# Só com flag (ou PGWHO_PROFILE) diferente do .env: sem flag o perfil nunca muda.
# Mantém o volume do banco e os segredos do .env; o update.sh sobe o resto.
SWITCHED=0
WANTED_PROFILE=servidor; [[ "$STATION" == 1 ]] && WANTED_PROFILE=estacao
if [[ -n "$EXISTING_PROFILE" && "$PROFILE_CHOSEN" == 1 && "$WANTED_PROFILE" != "$EXISTING_PROFILE" ]]; then
  profile_label() { if [[ "$1" == estacao ]]; then echo "estação (painel só nesta máquina)"; else echo "servidor (painel pela rede)"; fi; }
  section "Trocar o perfil desta instalação"
  echo -e "  Esta instalação é $(profile_label "$EXISTING_PROFILE"); você pediu $(profile_label "$WANTED_PROFILE")."
  echo -e "  A troca mantém o banco: instâncias, histórico, usuários, alertas e a licença."
  echo ""
  echo -e "  ${CYAN}[1]${RESET} Trocar para $(profile_label "$WANTED_PROFILE")"
  echo -e "  ${CYAN}[2]${RESET} Cancelar"
  SWITCH_CHOICE=""; HAS_TTY=1
  read -rp "  Escolha [1]: " SWITCH_CHOICE 2>/dev/null <"${PGWHO_TTY:-/dev/tty}" || HAS_TTY=0
  if [[ "${SWITCH_CHOICE:-1}" == "2" ]]; then
    info "Nada mudou."
    exit 0
  fi
  if [[ "$WANTED_PROFILE" == servidor && "$HAS_TTY" == 0 ]]; then
    error "A troca para servidor pergunta o domínio e a porta: rode o instalador num terminal."
    exit 1
  fi
  if [[ "$WANTED_PROFILE" == estacao ]]; then switch_to_station; else switch_to_server; fi
  info "Perfil trocado no .env (segredos e banco mantidos) ✓"
  SWITCHED=1
fi

# ── Detectar instalação existente ────────────────────────────────────────────

# Só o volume do pgwho (nome exato): outro projeto com TimescaleDB na mesma
# máquina — comum num notebook — tem um volume "*_timescaledb_data" também.
EXISTING_CONTAINERS=$(docker compose -f docker-compose.client.yml ps --quiet 2>/dev/null || true)

if [[ "$SWITCHED" != 1 ]] && { [[ -n "$EXISTING_CONTAINERS" ]] || docker volume ls --quiet 2>/dev/null | grep -qxE "${DATA_VOLUME_NAME:-pgwho_timescaledb_data}|pgwatchai_timescaledb_data"; }; then
  section "Instalação existente detectada"

  if [[ "${PGWHO_FRESH:-${PGWATCH_FRESH:-0}}" == "1" ]]; then
    REINSTALL=1
  else
    echo -e "  O pgwho já está instalado neste servidor."
    echo ""
    echo -e "  ${CYAN}[1]${RESET} Atualização normal    — mantém dados históricos de monitoramento"
    echo -e "  ${CYAN}[2]${RESET} Reinstalação limpa    — ${RED}APAGA${RESET} dados de monitoramento e recria do zero"
    echo -e "       ${DIM}(inclusive instâncias, usuários e alertas; veja abaixo se só esqueceu a senha)${RESET}"
    echo ""
    echo -e "  ${DIM}Esqueceu a senha? Não reinstale: docker exec -it pgwho_backend ./reset-password${RESET}"
    echo -e "  ${DIM}Dica: sem prompt, use: curl -fsSL .../install.sh | PGWHO_FRESH=1 bash${RESET}"
    echo ""
    read -rp "  Escolha [1]: " INSTALL_CHOICE </dev/tty
    INSTALL_CHOICE="${INSTALL_CHOICE:-1}"
    [[ "$INSTALL_CHOICE" == "2" ]] && REINSTALL=1 || REINSTALL=0
  fi

  if [[ "${REINSTALL:-0}" == "1" ]]; then
    warn "Removendo instalação anterior (containers + volumes)..."
    docker compose -f docker-compose.client.yml down -v 2>/dev/null || true
    docker rm -f pgwatch_backend pgwatch_watchshell pgwatch_db pgwatch_frontend pgwatch_updater 2>/dev/null || true
    docker volume rm pgwatchai_timescaledb_data pgwho_timescaledb_data 2>/dev/null || true

    warn "Removendo imagens antigas do pgwho..."
    docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' \
      | grep -E 'ghcr.io/wislanmoraes/(pgwho|pgwatchai)' \
      | awk '{print $2}' \
      | xargs -r docker rmi -f 2>/dev/null || true

    warn "Limpando imagens sem tag (dangling)..."
    docker image prune -f 2>/dev/null || true

    info "Instalação anterior removida ✓"
    echo ""
  else
    info "Executando atualização normal..."
    SKIP_SELF_UPDATE=1 bash update.sh
    exit 0
  fi
fi

# ── Configurar .env ───────────────────────────────────────────────────────────

section "Configurando variáveis de ambiente"

if [[ "$SWITCHED" == 1 ]]; then
  :
elif [[ -f ".env" ]]; then
  warn ".env já existe — pulando criação. Edite manualmente se necessário."
else
  # Valores gerados automaticamente
  DB_PASSWORD_GEN=$(openssl rand -hex 16)
  SECRET_KEY_GEN=$(openssl rand -hex 32)
  ENCRYPTION_KEY_GEN=$(openssl rand -base64 32 | tr '+/' '-_')   # chave Fernet (Issue #228)
  INSTALLATION_ID_GEN="inst-$(openssl rand -hex 16)"           # identidade da instalação (Issue #234)
  # Senha inicial do admin (Issue #264): nunca admin/admin. Mostrada só aqui no
  # terminal; o primeiro login exige trocar.
  ADMIN_PASSWORD_GEN=$(openssl rand -base64 24 | tr -d '/+=\n' | cut -c1-16)

  GHCR_USER_RESOLVED="wislanmoraes"
  STATION_ENV=""
  if [[ "$STATION" == 1 ]]; then
    # ── Estação (#323): sem perguntas ────────────────────────────────────────
    # Sem HTTPS (o painel só responde em 127.0.0.1), sem chave de IA (fica na
    # tela), porta: a primeira livre a partir de 8432.
    PGWHO_DOMAIN=""
    ANTHROPIC_API_KEY=""
    FRONTEND_PORT=$(first_free_port "$STATION_PORT_START") || {
      error "Nenhuma porta livre entre ${STATION_PORT_START} e $((STATION_PORT_START + 50))."
      exit 1
    }
    info "Painel em 127.0.0.1:${FRONTEND_PORT} ✓"
    STATION_ENV="$(station_env)"
  else
  echo ""
  echo -e "  Pressione ${CYAN}Enter${RESET} para aceitar o valor padrão indicado em ${CYAN}[colchetes]${RESET}."
  echo ""
  echo -e "  ${DIM}pgwho será instalado em: ${CYAN}${INSTALL_DIR}${RESET}"
  echo -e "  ${DIM}(para instalar em outro local: cd /outro/diretorio && curl ... | bash)${RESET}"
  echo ""

  # As imagens do pgwho são públicas (#239): o download não usa login nem
  # token. A licença é ativada depois, na tela (Configurações › Licença), com o
  # código PGW-... — o instalador não fala com o servidor de licenças.
  echo ""

  ask_server_network
  # ── Chave de IA (opcional) ────────────────────────────────────────────────
  echo -e "  ${CYAN}[OPCIONAL]${RESET} Chave de API de IA (Anthropic, OpenAI ou Google)"
  default "pode ser configurada depois na interface"
  read -rp "  ANTHROPIC_API_KEY [não configurado]: " ANTHROPIC_API_KEY_INPUT </dev/tty
  ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY_INPUT:-}"
  echo ""
  if small_machine; then
    STATION_ENV="$(small_server_env)"
    info "Máquina com ${D_MEM_GB} GB para o Docker: banco e backend com os tamanhos pequenos (no .env) ✓"
  fi

  # ── Resumo antes de gravar ────────────────────────────────────────────────
  echo -e "  ${DIM}─────────────────────────────────────────${RESET}"
  echo -e "  ${DIM}PGWHO_DOMAIN    = ${PGWHO_DOMAIN:-sem HTTPS}${RESET}"
  echo -e "  ${DIM}FRONTEND_PORT   = ${FRONTEND_PORT}${RESET}"
  echo -e "  ${DIM}DB_PASSWORD     = (gerado automaticamente)${RESET}"
  echo -e "  ${DIM}SECRET_KEY      = (gerado automaticamente)${RESET}"
  echo -e "  ${DIM}ANTHROPIC_API_KEY = ${ANTHROPIC_API_KEY:-não configurado}${RESET}"
  echo -e "  ${DIM}─────────────────────────────────────────${RESET}"
  echo ""

  fi

  HTTPS_ENV="$(https_env)"

  cat > .env <<EOF
# ── Banco de dados ────────────────────────────────────────────────────────────
DB_USER=pgwho
DB_NAME=pgwho
DB_PASSWORD=${DB_PASSWORD_GEN}

# ── Segurança ─────────────────────────────────────────────────────────────────
SECRET_KEY=${SECRET_KEY_GEN}
# Cifra as senhas das instâncias no banco interno. Guarde junto com o backup do
# banco e nunca troque: sem ela, as senhas gravadas não abrem.
PGWHO_ENCRYPTION_KEY=${ENCRYPTION_KEY_GEN}
# Identidade desta instalação para a licença: mantenha ao reinstalar.
PGWHO_INSTALLATION_ID=${INSTALLATION_ID_GEN}
# Senha inicial do admin: usada só no primeiro boot; o primeiro login exige trocar.
PGWHO_ADMIN_PASSWORD=${ADMIN_PASSWORD_GEN}

# ── Rede ──────────────────────────────────────────────────────────────────────
FRONTEND_PORT=${FRONTEND_PORT}
IMAGE_TAG=latest
${HTTPS_ENV}
${STATION_ENV}

# ── Integrações de IA (configure depois na UI se preferir) ────────────────────
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY}

# ── Collector ─────────────────────────────────────────────────────────────────
COLLECTOR_INTERVAL_SECONDS=60
ACTIVITY_SAMPLE_INTERVAL_SECONDS=5
ALERT_EVALUATION_INTERVAL_SECONDS=60

# ── Atualização (a licença é ativada na tela, com o código PGW-...) ──────────
GHCR_USER=${GHCR_USER_RESOLVED}
EOF

  chmod 600 .env   # senhas e chaves; os containers que o leem rodam como root
  info ".env criado ✓"
fi

# ── Primeira execução ─────────────────────────────────────────────────────────

section "Subindo containers"

SKIP_SELF_UPDATE=1 bash update.sh

# ── Resumo ────────────────────────────────────────────────────────────────────

section "Instalação concluída"

PORTA=$(grep -E '^FRONTEND_PORT=' .env 2>/dev/null | cut -d= -f2 || echo "80")
# Docker Desktop publica as portas no localhost do Windows/Mac; o IP da
# distro WSL ou da VM não é o endereço de acesso.
if [[ "${DOCKER_OS:-}" == *"Docker Desktop"* ]]; then
  IP=localhost
else
  IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
fi

DOMINIO=$(grep -E '^PGWHO_DOMAIN=' .env 2>/dev/null | cut -d= -f2 || true)
PERFIS=$(grep -E '^COMPOSE_PROFILES=' .env 2>/dev/null | cut -d= -f2 || true)

echo ""
echo -e "  ${GREEN}✅ pgwho instalado com sucesso!${RESET}"
echo ""
if [[ "$STATION" == 1 ]]; then
  # 127.0.0.1 e não localhost: o Docker publica só IPv4 em 127.0.0.1, e
  # localhost pode resolver primeiro para ::1.
  echo -e "  Acesse:       ${CYAN}http://127.0.0.1:${PORTA}${RESET}  (só neste computador)"
  echo ""
  warn "Esta instalação guarda as senhas das instâncias que você cadastrar, cifradas,"
  warn "e a chave fica no .env ao lado: use disco cifrado (FileVault, BitLocker ou LUKS)."
  default "Cadastre as instâncias com um usuário só de leitura (pg_monitor): o formulário"
  default "de cadastro mostra o SQL. Nunca com superusuário."
  default "O pgwho volta a se conectar às instâncias a cada vez que o computador liga,"
  default "em qualquer rede em que ele estiver. Para parar: docker compose stop"
  default "Disco: de 1,5 GB (3 instâncias tranquilas) a 5 GB (movimentadas), com 7 dias de histórico."
  # Máquina remota (sessão SSH, ou Linux de servidor com IP público): o
  # 127.0.0.1 é o dela, não o do navegador de quem instalou.
  if [[ -n "${SSH_CONNECTION:-}" ]] || { ! personal_computer && has_public_ipv4; }; then
    echo ""
    echo -e "  Esta máquina é remota? Do seu computador, abra um túnel e use o endereço acima:"
    echo -e "    ${CYAN}ssh -L ${PORTA}:127.0.0.1:${PORTA} ${USER:-usuario}@<endereço desta máquina>${RESET}"
    default "Para a equipe abrir pela rede, troque para servidor (mantém os dados):"
    echo -e "    ${CYAN}cd ${INSTALL_DIR} && curl -fsSL $BASE_URL/install.sh | bash -s -- --servidor${RESET}"
  fi
elif [[ -n "$DOMINIO" && ",${PERFIS}," == *",https,"* ]]; then
  echo -e "  Acesse:       ${CYAN}https://${DOMINIO}${RESET}"
  if [[ "$(grep -E '^PGWHO_TLS_INTERNAL=' .env 2>/dev/null | cut -d= -f2 || true)" == "true" ]]; then
    echo ""
    warn "Certificado próprio do pgwho (rede local): o navegador mostra \"não seguro\" até"
    warn "você confiar nele. Para confiar, exporte o certificado raiz:"
    echo -e "    ${CYAN}docker compose -f docker-compose.client.yml cp https:/data/caddy/pki/authorities/local/root.crt ./pgwho-ca.crt${RESET}"
    default "e importe o pgwho-ca.crt como autoridade raiz confiável em cada computador que acessa:"
    default "Windows: certmgr.msc › Autoridades de Certificação Raiz Confiáveis › Importar"
    default "macOS: Acesso às Chaves › Sistema, e marque \"Confiar sempre\""
    default "Linux: copie para /usr/local/share/ca-certificates/ e rode update-ca-certificates"
    if ! [[ "$DOMINIO" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      default "O nome ${DOMINIO} também precisa resolver nesses computadores (DNS interno ou arquivo hosts)."
    fi
  else
    default "o certificado sai no primeiro acesso; se falhar: docker logs pgwho_https"
  fi
else
  echo -e "  Acesse:       ${CYAN}http://${IP}:${PORTA}${RESET}"
  # #269: painel sem HTTPS num servidor com IP público = senha e sessão em
  # texto puro pela internet. Só um aviso: a decisão (firewall, rede interna, proxy
  # próprio) é de quem instala.
  if has_public_ipv4; then
    echo ""
    warn "Este servidor tem IP público e o painel está sem HTTPS: a senha do login"
    warn "e as senhas das instâncias passariam em texto puro pela internet."
    warn "A porta que o Docker publica passa por fora do ufw e do firewalld: fechar a"
    warn "${PORTA} neles não basta. Use o firewall do provedor de nuvem, um domínio com"
    warn "HTTPS (PGWHO_DOMAIN, docs/atualizacao-clientes.md) ou a instalação de estação"
    warn "(--estacao), aberta só por túnel SSH."
  fi
fi
if [[ "$STATION" != 1 ]]; then
  echo ""
  default "Como servidor, o pgwho tem acesso de administrador a esta máquina (socket do"
  default "Docker, para a atualização pela tela e o WatchShell): proteja a conta admin."
fi
INITIAL_PW=$(grep -E '^PGWHO_ADMIN_PASSWORD=' .env 2>/dev/null | cut -d= -f2- || true)
if [[ -n "$INITIAL_PW" && "$SWITCHED" != 1 ]]; then
  echo -e "  Login:        ${CYAN}admin / ${INITIAL_PW}${RESET}  ← senha inicial; o primeiro acesso pede uma nova"
else
  echo -e "  Login:        ${CYAN}admin${RESET} com a senha que você já usava"
fi
echo -e "  Esqueceu a senha? ${CYAN}docker exec -it pgwho_backend ./reset-password${RESET}"
echo ""
echo -e "  Licença:      ${CYAN}Configurações › Licença${RESET} — cole o código de ativação (PGW-...)"
echo ""
echo -e "  Arquivos em:  ${CYAN}${INSTALL_DIR}${RESET}"
echo ""
echo -e "  Para atualizar no futuro:"
echo -e "    ${CYAN}cd ${INSTALL_DIR} && ./update.sh${RESET}"
echo ""
