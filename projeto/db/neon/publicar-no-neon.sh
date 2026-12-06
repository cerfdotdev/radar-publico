#!/bin/sh
# Inicializa o banco do Neon com as tabelas do Radar Público (docs/deploy-render-neon.md).
#
# O Neon não deixa o servidor ler arquivos do disco (o COPY FROM '/arquivo' do 03-carga.sql), e
# carregar as linhas brutas lá dentro gastaria o 1 GB do plano gratuito com tabelas temporárias.
# Então a carga é a de sempre, no db-server do docker-compose.yml (db/init/*), e este script
# copia o resultado já pronto (schema, dados, índices e estatísticas por coluna) para o Neon com
# pg_dump/pg_restore. Depois cria o usuário só leitura da API, como o 05-usuario-api.sh, e
# atualiza as estatísticas do planejador, que o pg_dump não leva.
#
# Uso, a partir de projeto/ (as credenciais ficam só no ambiente, nunca no repositório):
#   docker compose up -d db-server        # espera ficar "healthy" (carga completa)
#   export NEON_DATABASE_URL='postgresql://<dono>:<senha>@<host>/<banco>?sslmode=require'
#   export POSTGRES_API_PASSWORD='<senha forte para o usuário da API>'
#   db/neon/publicar-no-neon.sh
#
# NEON_DATABASE_URL é a connection string do dono do banco (ex.: neondb_owner), direta (sem
# "-pooler"). O banco precisa estar vazio: o script não apaga nada que já exista lá.
set -eu

: "${NEON_DATABASE_URL:?defina NEON_DATABASE_URL (connection string do dono do banco no Neon)}"
: "${POSTGRES_API_PASSWORD:?defina POSTGRES_API_PASSWORD (senha do usuário só leitura da API)}"
API_USER="${POSTGRES_API_USER:-radar_api}"
# O mesmo padrão do 05-usuario-api.sh; o backend também define o seu por sessão (app/db.py).
API_TIMEOUT="${POSTGRES_API_STATEMENT_TIMEOUT:-5s}"
JOBS="${PG_RESTORE_JOBS:-4}"

cd "$(dirname "$0")/../.."

for programa in docker psql pg_restore; do
    command -v "$programa" >/dev/null || { echo "neon: falta o $programa" >&2; exit 1; }
done

# 1. O db-server local precisa ter terminado a carga: o healthcheck só passa depois do
#    05-usuario-api.sh, o último script de db/init.
container=$(docker compose ps -q db-server)
if [ -z "$container" ] || [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" != healthy ]; then
    echo "neon: suba o banco local e espere a carga terminar: docker compose up -d db-server" >&2
    exit 1
fi

# 2. O banco do Neon precisa estar vazio.
if [ "$(psql "$NEON_DATABASE_URL" -tAc "SELECT to_regclass('public.servidor') IS NOT NULL")" = t ]; then
    echo "neon: a tabela servidor já existe no Neon; nada foi alterado" >&2
    exit 1
fi

dump=$(mktemp)
trap 'rm -f "$dump"' EXIT

# 3. Cópia do banco local, sem dono nem permissões (no Neon tudo pertence ao dono do banco).
echo "neon: exportando o banco local (pg_dump)"
docker compose exec -T db-server sh -c \
    'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl' > "$dump"

# 4. Restauração no Neon: extensão pg_trgm, tabelas, dados, índices e chaves.
echo "neon: restaurando no Neon (pg_restore, $JOBS em paralelo)"
pg_restore --no-owner --no-acl --exit-on-error --jobs "$JOBS" --dbname "$NEON_DATABASE_URL" "$dump"

# 5. Usuário da API: só leitura, com tempo máximo por consulta e limite de conexões. Criado
#    por SQL, e não pelo console do Neon, para não entrar no papel neon_superuser.
echo "neon: criando o usuário só leitura $API_USER"
psql "$NEON_DATABASE_URL" -v ON_ERROR_STOP=1 -q \
    -v usuario="$API_USER" -v senha="$POSTGRES_API_PASSWORD" -v timeout="$API_TIMEOUT" <<'EOF'
SELECT current_database() AS banco,
       EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'usuario') AS existe \gset
\if :existe
ALTER ROLE :"usuario" LOGIN PASSWORD :'senha' CONNECTION LIMIT 50;
\else
CREATE ROLE :"usuario" LOGIN PASSWORD :'senha' CONNECTION LIMIT 50;
\endif
ALTER ROLE :"usuario" SET statement_timeout = :'timeout';
ALTER ROLE :"usuario" SET default_transaction_read_only = on;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE :"banco" TO :"usuario";
GRANT USAGE ON SCHEMA public TO :"usuario";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO :"usuario";
EOF

# 6. Estatísticas do planejador (o pg_dump não as copia; sem elas, buscas por cargo ou órgão
#    raros levam segundos, docs/banco.md) e o resumo do que chegou.
echo "neon: atualizando as estatísticas (VACUUM ANALYZE)"
psql "$NEON_DATABASE_URL" -v ON_ERROR_STOP=1 -q -c 'VACUUM ANALYZE servidor, cargo, orgao'
psql "$NEON_DATABASE_URL" -v ON_ERROR_STOP=1 -P footer=off \
    -c "SELECT situacao, count(*) FROM servidor GROUP BY situacao ORDER BY situacao" \
    -c "SELECT pg_size_pretty(pg_database_size(current_database())) AS tamanho_do_banco"
echo "neon: pronto. No Render, DATABASE_URL usa o usuário $API_USER (não o dono do banco)."
