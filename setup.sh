#!/usr/bin/env bash
set -euo pipefail

# ── cores ──────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()    { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── variáveis ──────────────────────────────────────────────────────────────
NODE_VERSION="20"
PG_VERSION="15"
DB_NAME="evolution_db"
DB_USER="evolution"
DB_PASS="${DB_PASS:-$(openssl rand -hex 16)}"
REPO_URL="https://github.com/EvolutionAPI/evolution-api.git"
INSTALL_DIR="$(pwd)"

# ── 1. Pré-requisitos do sistema ──────────────────────────────────────────
info "Atualizando lista de pacotes..."
sudo apt-get update -qq

info "Instalando dependências base..."
sudo apt-get install -y -qq \
  curl git build-essential ca-certificates gnupg lsb-release openssl

# ── 2. NVM + Node.js ──────────────────────────────────────────────────────
if ! command -v nvm &>/dev/null && [ ! -d "$HOME/.nvm" ]; then
  info "Instalando NVM..."
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
fi

export NVM_DIR="$HOME/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"

info "Instalando Node.js $NODE_VERSION LTS..."
nvm install "$NODE_VERSION"
nvm use "$NODE_VERSION"
nvm alias default "$NODE_VERSION"

node -v && npm -v

# ── 3. PM2 ────────────────────────────────────────────────────────────────
info "Instalando PM2 globalmente..."
npm install -g pm2 --silent

# ── 4. PostgreSQL ─────────────────────────────────────────────────────────
if ! command -v psql &>/dev/null; then
  info "Adicionando repositório PostgreSQL $PG_VERSION..."
  sudo install -d /usr/share/postgresql-common/pgdg
  sudo curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
    https://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
    | sudo tee /etc/apt/sources.list.d/pgdg.list > /dev/null
  sudo apt-get update -qq
  sudo apt-get install -y -qq "postgresql-$PG_VERSION"
fi

sudo systemctl enable --now postgresql

info "Criando banco '$DB_NAME' e usuário '$DB_USER'..."
sudo -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" \
  | grep -q 1 || sudo -u postgres psql -c "CREATE USER $DB_USER WITH PASSWORD '$DB_PASS';"
sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" \
  | grep -q 1 || sudo -u postgres psql -c "CREATE DATABASE $DB_NAME OWNER $DB_USER;"
sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE $DB_NAME TO $DB_USER;"

# ── 5. Redis ──────────────────────────────────────────────────────────────
if ! command -v redis-server &>/dev/null; then
  info "Instalando Redis..."
  sudo apt-get install -y -qq redis-server
fi
sudo systemctl enable --now redis-server
info "Redis status: $(redis-cli ping)"

# ── 6. RabbitMQ ───────────────────────────────────────────────────────────
if ! command -v rabbitmq-server &>/dev/null; then
  info "Adicionando repositório RabbitMQ..."
  curl -fsSL https://packagecloud.io/rabbitmq/rabbitmq-server/gpgkey \
    | sudo gpg --dearmor -o /usr/share/keyrings/rabbitmq.gpg
  echo "deb [signed-by=/usr/share/keyrings/rabbitmq.gpg] \
    https://packagecloud.io/rabbitmq/rabbitmq-server/ubuntu/ \
    $(lsb_release -cs) main" \
    | sudo tee /etc/apt/sources.list.d/rabbitmq.list > /dev/null

  # Erlang (dependência do RabbitMQ)
  curl -fsSL https://packagecloud.io/rabbitmq/erlang/gpgkey \
    | sudo gpg --dearmor -o /usr/share/keyrings/rabbitmq-erlang.gpg
  echo "deb [signed-by=/usr/share/keyrings/rabbitmq-erlang.gpg] \
    https://packagecloud.io/rabbitmq/erlang/ubuntu/ \
    $(lsb_release -cs) main" \
    | sudo tee /etc/apt/sources.list.d/rabbitmq-erlang.list > /dev/null

  sudo apt-get update -qq
  sudo apt-get install -y -qq erlang-base rabbitmq-server
fi
sudo systemctl enable --now rabbitmq-server
sudo rabbitmq-plugins enable rabbitmq_management 2>/dev/null || true

# ── 7. Clonar / atualizar Evolution API ───────────────────────────────────
if [ ! -f "$INSTALL_DIR/package.json" ]; then
  info "Clonando Evolution API..."
  git clone "$REPO_URL" "$INSTALL_DIR" --depth=1 || \
    error "Falha ao clonar o repositório. Verifique a conectividade."
else
  info "Repositório já presente, atualizando..."
  git -C "$INSTALL_DIR" pull --ff-only
fi

info "Instalando dependências npm..."
npm install --prefix "$INSTALL_DIR" --silent

# ── 8. Gerar .env se não existir ─────────────────────────────────────────
if [ ! -f "$INSTALL_DIR/.env" ]; then
  API_KEY="$(openssl rand -hex 32)"
  info "Gerando arquivo .env..."
  sed \
    -e "s|DB_PASS_PLACEHOLDER|$DB_PASS|g" \
    -e "s|API_KEY_PLACEHOLDER|$API_KEY|g" \
    "$INSTALL_DIR/.env.example" > "$INSTALL_DIR/.env" 2>/dev/null || \
    cp "$INSTALL_DIR/.env" "$INSTALL_DIR/.env" 2>/dev/null || true

  cat > "$INSTALL_DIR/.env" <<EOF
# ── Servidor ─────────────────────────────────────────────────
SERVER_URL=http://localhost:8080
SERVER_PORT=8080
SERVER_TYPE=http

# ── Autenticação ─────────────────────────────────────────────
AUTHENTICATION_TYPE=apikey
AUTHENTICATION_API_KEY=$API_KEY
AUTHENTICATION_EXPOSE_IN_FETCH_INSTANCES=true

# ── Banco de dados (PostgreSQL) ───────────────────────────────
DATABASE_PROVIDER=postgresql
DATABASE_CONNECTION_URI=postgresql://$DB_USER:$DB_PASS@localhost:5432/$DB_NAME
DATABASE_CONNECTION_CLIENT_NAME=evolution_api
DATABASE_SAVE_DATA_INSTANCE=true
DATABASE_SAVE_DATA_NEW_MESSAGE=true
DATABASE_SAVE_MESSAGE_UPDATE=true
DATABASE_SAVE_DATA_CONTACTS=true
DATABASE_SAVE_DATA_CHATS=true

# ── Redis ─────────────────────────────────────────────────────
CACHE_REDIS_ENABLED=true
CACHE_REDIS_URI=redis://localhost:6379
CACHE_REDIS_PREFIX_KEY=evolution
CACHE_REDIS_SAVE_INSTANCES=true
CACHE_LOCAL_ENABLED=false

# ── RabbitMQ ──────────────────────────────────────────────────
RABBITMQ_ENABLED=true
RABBITMQ_URI=amqp://guest:guest@localhost:5672
RABBITMQ_EXCHANGE_NAME=evolutionapi
RABBITMQ_GLOBAL_ENABLED=true

# ── Webhook ───────────────────────────────────────────────────
WEBHOOK_GLOBAL_ENABLED=true
WEBHOOK_GLOBAL_URL=
WEBHOOK_GLOBAL_WEBHOOK_BY_EVENTS=false
WEBHOOK_EVENTS_APPLICATION_STARTUP=true
WEBHOOK_EVENTS_QRCODE_UPDATED=true
WEBHOOK_EVENTS_MESSAGES_SET=true
WEBHOOK_EVENTS_MESSAGES_UPSERT=true
WEBHOOK_EVENTS_MESSAGES_UPDATE=true
WEBHOOK_EVENTS_MESSAGES_DELETE=true
WEBHOOK_EVENTS_SEND_MESSAGE=true
WEBHOOK_EVENTS_CONTACTS_SET=true
WEBHOOK_EVENTS_CONTACTS_UPSERT=true
WEBHOOK_EVENTS_CONTACTS_UPDATE=true
WEBHOOK_EVENTS_PRESENCE_UPDATE=true
WEBHOOK_EVENTS_CHATS_SET=true
WEBHOOK_EVENTS_CHATS_UPSERT=true
WEBHOOK_EVENTS_CHATS_UPDATE=true
WEBHOOK_EVENTS_CHATS_DELETE=true
WEBHOOK_EVENTS_GROUPS_UPSERT=true
WEBHOOK_EVENTS_GROUP_UPDATE=true
WEBHOOK_EVENTS_GROUP_PARTICIPANTS_UPDATE=true
WEBHOOK_EVENTS_CONNECTION_UPDATE=true
WEBHOOK_EVENTS_CALL=true
WEBHOOK_EVENTS_NEW_JWT_TOKEN=false

# ── Logs ──────────────────────────────────────────────────────
LOG_LEVEL=ERROR,WARN,DEBUG,INFO,LOG,VERBOSE,DARK,WEBHOOKS
LOG_COLOR=true
LOG_BAILEYS=error

# ── Sessões WhatsApp ──────────────────────────────────────────
DEL_INSTANCE=false
CONFIG_SESSION_PHONE_CLIENT=Evolution API
CONFIG_SESSION_PHONE_NAME=Chrome

# ── Armazenamento de mídia ────────────────────────────────────
STORE_MESSAGES=true
STORE_MESSAGE_UP=true
STORE_CONTACTS=true
STORE_CHATS=true
EOF

  info "-------------------------------------------------------------"
  info "Credenciais geradas automaticamente:"
  info "  DB_USER : $DB_USER"
  info "  DB_PASS : $DB_PASS"
  info "  API_KEY : $API_KEY"
  warn "Guarde essas credenciais em local seguro!"
  info "-------------------------------------------------------------"
else
  warn ".env já existe — pulando geração de credenciais."
fi

# ── 9. Migrations Prisma ──────────────────────────────────────────────────
info "Executando migrations do banco (Prisma)..."
cd "$INSTALL_DIR"
npx prisma generate 2>/dev/null || true
npx prisma migrate deploy 2>/dev/null || \
  warn "Migrate deploy falhou — tente manualmente: npx prisma db push"

# ── 10. Iniciar com PM2 ───────────────────────────────────────────────────
info "Iniciando Evolution API com PM2..."
pm2 start "$INSTALL_DIR/ecosystem.config.js" || \
  pm2 restart evolution-api 2>/dev/null || true

pm2 save
info "Configurando PM2 para iniciar no boot do sistema..."
pm2 startup | tail -1 | grep "sudo" | bash 2>/dev/null || \
  warn "Execute manualmente: $(pm2 startup | tail -1)"

# ── Resumo final ──────────────────────────────────────────────────────────
echo ""
info "================================================================="
info "  Evolution API instalada com sucesso!"
info "================================================================="
info "  URL da API : http://localhost:8080"
info "  Manager   : http://localhost:8080/manager"
info "  RabbitMQ  : http://localhost:15672 (guest/guest)"
info "  PM2 status: pm2 status"
info "  Logs      : pm2 logs evolution-api"
info "================================================================="
