#!/bin/bash

set -Eeuo pipefail

# ==========================================
# RESTAURAÇÃO REAL DO POSTGRESQL DE PRODUÇÃO
# ==========================================

S3_BUCKET="s3://smart-construction-backup/database"

DB_CONTAINER="smart-construction-db-1"
DB_NAME="smart_construction"
DB_USER="smart_migrator"

WORK_DIR=$(mktemp -d /tmp/restore_production.XXXXXX)
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

DUMP=""

cleanup() {
    docker exec "$DB_CONTAINER" rm -f /tmp/restore.dump \
        >/dev/null 2>&1 || true

    rm -rf "$WORK_DIR"
}

trap cleanup EXIT

echo "=========================================="
echo " RESTAURACAO DO BANCO DE PRODUCAO"
echo "=========================================="

# 1. Verifica se o PostgreSQL está funcionando

docker exec "$DB_CONTAINER" \
    pg_isready -U "$DB_USER" -d "$DB_NAME"

# 2. Busca o backup mais recente no S3

DUMP=$(aws s3 ls "$S3_BUCKET/" |
    awk '$4 ~ /\.dump$/ {print $1, $2, $4}' |
    sort -k1,2 |
    tail -n1 |
    awk '{print $3}')

if [[ -z "$DUMP" ]]; then
    echo "ERRO: Nenhum backup encontrado."
    exit 1
fi

echo "Backup selecionado: $DUMP"

# 3. Baixa o backup

aws s3 cp "$S3_BUCKET/$DUMP" "$WORK_DIR/restore.dump"

# 4. Valida o arquivo antes de qualquer alteração

docker cp "$WORK_DIR/restore.dump" \
    "$DB_CONTAINER:/tmp/restore.dump"

docker exec "$DB_CONTAINER" \
    pg_restore --list /tmp/restore.dump >/dev/null

echo "Backup validado."

# 5. Cria backup de segurança do banco atual

echo "Criando backup preventivo da produção..."

docker exec "$DB_CONTAINER" \
    pg_dump -U "$DB_USER" -Fc "$DB_NAME" \
    > "$WORK_DIR/pre-restore.dump"

aws s3 cp "$WORK_DIR/pre-restore.dump" \
    "$S3_BUCKET/pre-restore/pre-restore_$TIMESTAMP.dump"

echo "Backup preventivo enviado ao S3."

# 6. Encerra conexões existentes

docker exec "$DB_CONTAINER" \
    psql -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 \
    -c "SELECT pg_terminate_backend(pid)
        FROM pg_stat_activity
        WHERE datname = '$DB_NAME'
        AND pid <> pg_backend_pid();"

# 7. Apaga e recria o banco de produção

echo "Recriando banco de produção..."

docker exec "$DB_CONTAINER" \
    dropdb -U "$DB_USER" --if-exists "$DB_NAME"

docker exec "$DB_CONTAINER" \
    createdb -U "$DB_USER" -O "$DB_USER" "$DB_NAME"

# 8. Restaura o backup no banco de produção

echo "Restaurando dados..."

docker exec "$DB_CONTAINER" \
    pg_restore \
    -U "$DB_USER" \
    -d "$DB_NAME" \
    --no-owner \
    --no-privileges \
    --exit-on-error \
    --single-transaction \
    /tmp/restore.dump

# 9. Verifica se o banco voltou a responder

docker exec "$DB_CONTAINER" \
    pg_isready -U "$DB_USER" -d "$DB_NAME"

docker exec "$DB_CONTAINER" \
    psql -U "$DB_USER" -d "$DB_NAME" \
    -c "SELECT current_database(), current_timestamp;"

echo "=========================================="
echo " RESTAURACAO CONCLUIDA COM SUCESSO"
echo "=========================================="