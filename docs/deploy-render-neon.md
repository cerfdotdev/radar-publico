# Deploy no Render com o banco no Neon

O Radar Público roda no [Render](https://render.com), com o banco PostgreSQL no [Neon](https://neon.com). A configuração dos serviços fica no Blueprint [`render.yaml`](../render.yaml), e a única credencial, a `DATABASE_URL`, fica só no painel do Render.

| | |
|---|---|
| Site | <https://radar-publico.onrender.com> |
| API | <https://radar-publico-backend.onrender.com/api/health> |
| Repositório | <https://github.com/cerfdotdev/radar-publico> |

## Arquitetura

```
navegador ──HTTPS──> radar-publico (Render, Static Site: o build do Vite)
                       │  /api/*  (regra de reescrita do Render)
                       ▼
                     radar-publico-backend (Render, Web Service: projeto/backend/Dockerfile,
                       │                     Flask + Gunicorn)
                       │  DATABASE_URL, TLS (sslmode=require)
                       ▼
                     Neon: projeto PostgreSQL 18 em São Paulo (aws-sa-east-1), banco "radar"
```

- **Backend.** É o mesmo `projeto/backend/Dockerfile` do `docker-compose.yml`. O backend já lia o banco da variável `DATABASE_URL` (`projeto/backend/app/config.py`), então nenhum código mudou: só o valor dela, que agora aponta para o Neon.
- **Frontend.** No compose, o nginx do frontend serve o site e repassa `/api/` ao backend. No Render, o site é um Static Site, e uma regra de reescrita faz esse repasse: o navegador continua falando só com a própria origem (a CSP mantém `connect-src 'self'`). Os cabeçalhos de segurança do nginx (`projeto/frontend/security-headers.conf`) foram repetidos no `render.yaml`.
- **Banco.** O Neon guarda o banco carregado pelos mesmos scripts de `projeto/db/init`, copiado já pronto (seção 1). O backend conecta com o usuário `radar_api`, só leitura, e não com o dono do banco.

## 1. Banco no Neon

### 1.1 Projeto e banco

1. No [console do Neon](https://console.neon.tech), **New Project**: PostgreSQL 18, região **AWS São Paulo (`aws-sa-east-1`)**, a mais próxima dos usuários. O projeto nasce com a branch `production` e o papel `neondb_owner`, dono dos bancos.
2. Crie o banco `radar`, de dono `neondb_owner`. Pelo console: **Branches → production → Databases → New database**. Pela [CLI do Neon](https://neon.com/docs/reference/neon-cli):

   ```bash
   neon databases create --project-id <id do projeto> --branch production \
       --name radar --owner-name neondb_owner
   ```

3. Copie a connection string do dono do banco: no console, **Connect**, banco `radar`, papel `neondb_owner`, **com "Connection pooling" desligado** (host sem `-pooler`). Pela CLI: `neon connection-string production --project-id <id> --database-name radar --role-name neondb_owner`. Guarde-a fora do repositório, por exemplo num arquivo com permissão 600:

   ```bash
   mkdir -p ~/.config/radar-publico && chmod 700 ~/.config/radar-publico
   # NEON_DATABASE_URL='postgresql://neondb_owner:<senha>@<host>/radar?sslmode=require&channel_binding=require'
   # POSTGRES_API_PASSWORD='<senha forte, gerada, para o usuário da API>'
   $EDITOR ~/.config/radar-publico/neon.env && chmod 600 ~/.config/radar-publico/neon.env
   ```

   A senha do usuário da API pode ser gerada com `python3 -c 'import secrets; print(secrets.token_urlsafe(32))'`.

**Por que a conexão direta, e não a com pooling.** O pooler do Neon é um PgBouncer em modo transação. O backend já tem o próprio pool (`psycopg_pool`, `projeto/backend/app/db.py`) e define o `statement_timeout` por sessão, o que o modo transação não preserva. Com 2 workers × 4 threads, o backend abre no máximo 8 conexões, longe do limite do Neon.

### 1.2 Tabelas e dados

O `03-carga.sql` lê os arquivos do dados.gov.br com `COPY ... FROM '/arquivo'`, que roda no servidor do banco, e o Neon não deixa o servidor ler arquivos do disco. Carregar as linhas brutas no Neon também gastaria boa parte do 1 GB do plano gratuito com tabelas temporárias. Por isso a carga é a de sempre, no `db-server` do compose, e o script [`projeto/db/neon/publicar-no-neon.sh`](../projeto/db/neon/publicar-no-neon.sh) copia o resultado pronto para o Neon:

```bash
cd projeto
docker compose up -d db-server          # baixa os arquivos e carrega; espere ficar "healthy"
set -a; . ~/.config/radar-publico/neon.env; set +a
db/neon/publicar-no-neon.sh
```

O script:

1. confere que o `db-server` local terminou a carga (o healthcheck só passa depois do último script de `db/init`);
2. recusa continuar se o banco do Neon já tiver a tabela `servidor` (não apaga nada);
3. exporta o banco local com `pg_dump --format=custom --no-owner --no-acl` e restaura no Neon com `pg_restore`: a extensão `pg_trgm`, as tabelas `orgao`, `cargo` e `servidor`, os dados, os índices de `04-indices.sql` e as estatísticas por coluna (`SET STATISTICS`);
4. cria o usuário `radar_api` com o mesmo SQL de `05-usuario-api.sh`: só leitura (`default_transaction_read_only`), `statement_timeout` de 5 s, no máximo 50 conexões e só `SELECT`. Ele é criado por SQL, e não pelo console, para não entrar no papel `neon_superuser`;
5. roda `VACUUM ANALYZE` nas três tabelas, porque o `pg_dump` não leva as estatísticas do planejador (sem elas, buscas por cargo ou órgão raros levam segundos, [banco.md](banco.md));
6. mostra as contagens e o tamanho do banco.

Resultado da carga no Neon (25 s):

```
  situacao  |  count
------------+---------
 aposentado |  412354
 ativo      | 1092162

 tamanho_do_banco
------------------
 639 MB
```

O plano gratuito do Neon permite 1 GB por projeto.

### 1.3 A `DATABASE_URL` do backend

É a connection string do `radar_api`, no mesmo host direto:

```
postgresql://radar_api:<senha do radar_api>@<host direto do Neon>/radar?sslmode=require&channel_binding=require
```

Conferência com o próprio usuário da API:

```bash
psql "$DATABASE_URL" -c "SELECT current_user, rolsuper FROM pg_roles WHERE rolname = current_user"
#  radar_api | f
psql "$DATABASE_URL" -c "CREATE TABLE x (i int)"
# ERROR:  cannot execute CREATE TABLE in a read-only transaction
```

## 2. Aplicação no Render

### 2.1 Blueprint

1. No [painel do Render](https://dashboard.render.com), **New → Blueprint**. Em **Public Git Repository**, informe `https://github.com/cerfdotdev/radar-publico` (o repositório é público; não precisa autorizar o app do Render no GitHub), dê o nome `radar-publico` ao Blueprint e escolha a branch `deploy/render-neon`. O Render lê o [`render.yaml`](../render.yaml) da raiz e mostra os dois serviços.
2. O Render pede o valor de `DATABASE_URL` (declarada com `sync: false`, sem valor no arquivo): cole a connection string do `radar_api` da seção 1.3. Ela fica salva só no Render, nas variáveis de ambiente do serviço.

   Não use a connection string que o console do Neon mostra por padrão (papel `neondb_owner`, banco `neondb`, host `-pooler`). Foi o que aconteceu no primeiro deploy: a API respondeu 500, com `relation "servidor" does not exist` no log, porque o backend estava no banco vazio `neondb`. A correção foi trocar o valor em **Environment → Edit** e salvar com **Save, rebuild, and deploy**. Para conferir qual banco e usuário o Render está usando, rode como dono no Neon `SELECT datname, usename FROM pg_stat_activity WHERE backend_type = 'client backend'`: o esperado é `radar | radar_api`.
3. **Deploy Blueprint**. O Render constrói a imagem do backend pelo Dockerfile e o site com `npm ci && npm run build`.

### 2.2 O que o `render.yaml` configura

**`radar-publico-backend`** (Web Service, plano gratuito, região Virginia):

| Campo | Valor | Por quê |
|---|---|---|
| `runtime` | `docker` | Usa o Dockerfile do backend, sem comando de build ou start à parte (o `CMD` do Dockerfile sobe o Gunicorn) |
| `dockerContext` / `dockerfilePath` | `./projeto/backend` / `./projeto/backend/Dockerfile` | O repositório tem backend, frontend e desktop |
| `healthCheckPath` | `/api/health` | O Render só troca a versão no ar quando a nova responde 200; essa rota não toca no banco |
| `DATABASE_URL` | `sync: false` | Pedida no painel; nunca está no repositório |
| `PORT` | `5000` | O Render encaminha para a porta em `PORT` (padrão 10000); o Gunicorn da imagem escuta na 5000 |
| `DB_POOL_TIMEOUT_S`, `DB_CONNECT_TIMEOUT_S` | `10` | O Neon suspende o banco depois de 5 min parado; a primeira conexão depois disso, até São Paulo, passa dos 3 s padrão |
| `PROXY_HOPS` | `6` | Posição do IP do cliente no `X-Forwarded-For`, contando da direita, para os limites por IP (seção 3.1) |
| `region` | `virginia` | O Render não tem região no Brasil; Virginia é a mais próxima do Neon em São Paulo |

**`radar-publico`** (Static Site): `rootDir` `projeto/frontend`, `npm ci --ignore-scripts && npm run build`, publica `dist`, Node 24.22.0 (o do Dockerfile do frontend). Regras de reescrita, nesta ordem: `/api/*` → `https://radar-publico-backend.onrender.com/api/*` e `/*` → `/index.html` (rotas da SPA). Os cabeçalhos de segurança e de cache são os do nginx do frontend.

Os dois serviços acompanham a branch `deploy/render-neon` ([PR #86](https://github.com/cerfdotdev/radar-publico/pull/86)). A branch não foi para a `main` porque o GitHub Actions está desligado no repositório, e a regra da `main` exige o check `ci-ok` do CI. Como o repositório entrou pela URL pública, sem o app do Render no GitHub, não há deploy automático: depois de um push, use **Manual Deploy → Deploy latest commit** em cada serviço e **Manual sync** no Blueprint (que aplica mudanças do `render.yaml`). Com o GitHub conectado ao Render, valeria o `autoDeployTrigger: commit` do arquivo.

### 2.3 Credenciais fora do repositório

- A `DATABASE_URL` existe em dois lugares: no Render (variável de ambiente do serviço, mostrada mascarada no painel) e no arquivo local `~/.config/radar-publico/neon.env` (permissão 600, fora do clone).
- O `.gitignore` ignora `.env`, `.env.local` e `.neon/` (contexto local da CLI do Neon).
- O backend usa o `radar_api`, só leitura: mesmo com a `DATABASE_URL` vazada, ninguém altera os dados.
- A conexão com o Neon é sempre por TLS (`sslmode=require&channel_binding=require`).

## 3. Verificação

```bash
curl https://radar-publico-backend.onrender.com/api/health
# {"status":"ok"}
curl 'https://radar-publico.onrender.com/api/servidores?nome=MARIA%20DA%20SILVA'
# {"data":[{"cargo":"TECNICO DO SEGURO SOCIAL", ... }], "meta": { ... }}
```

E no navegador: <https://radar-publico.onrender.com>, busca por nome, por cargo e órgão, por nome parecido, paginação e detalhe.

### 3.1 O IP do cliente atrás do Render

O backend limita requisições por IP (`RATE_LIMIT_REQUESTS`, `RATE_LIMIT_SIMILAR_REQUESTS`) e acha o IP do cliente no `X-Forwarded-For`, na posição `PROXY_HOPS` contando da direita (`ProxyFix`, `projeto/backend/app/rate_limit.py`). No compose, só o nginx do frontend fica na frente, e o padrão é 1. No Render, o log de acesso do Gunicorn (registrado por alguns minutos com `GUNICORN_CMD_ARGS=--access-logformat ...`) mostrou que uma busca feita pelo site chega assim:

```
X-Forwarded-For: <cliente>, <CDN>, <CDN>, <saída do Static Site>, <CDN>, <balanceador do Render (10.x)>
```

Com `PROXY_HOPS=1`, a chave seria o IP interno do balanceador, e todos os visitantes dividiriam uns poucos contadores. Com `PROXY_HOPS=6`, a chave é o cliente: pelo site, um `X-Forwarded-For` forjado entra à esquerda da lista e não muda a 6ª posição a partir da direita (30 buscas paralelas, com ou sem cabeçalho forjado: 20 respostas 200 e 10 respostas 429). Quem chama o backend direto, sem passar pelo site, chega com só 3 entradas: sem cabeçalho, cai no IP do balanceador; com um `X-Forwarded-For` de 3 ou mais entradas forjadas, escolhe a própria chave. Para isso não importar, o endereço do backend não aparece no site, e o banco continua protegido pelo pool, pelo `statement_timeout` e pelo usuário só leitura.

## 4. Limitações do plano gratuito

- **O backend dorme.** O Render desliga um Web Service gratuito depois de 15 min sem requisições e documenta até ~1 min para religá-lo. Medido aqui depois de ~25 min sem acessos: a primeira busca pelo site ficou em "Buscando…" por ~25 s e voltou com os resultados; as seguintes levam ~1 s. Se um religamento passar dos 20 s que o site espera (`SEARCH_TIMEOUT_MS`), ele mostra o erro de tempo esgotado, e a busca seguinte funciona. O Static Site não dorme.
- **O Neon suspende o banco** depois de 5 min sem consultas (não dá para desligar no plano gratuito). A primeira busca depois disso leva até ~1 s a mais.
- **Latência.** O Render roda em Virginia e o Neon em São Paulo: cada ida ao banco custa ~120 ms. As respostas da busca e do detalhe têm `Cache-Control` e `ETag` ([README](../README.md#cache)), então o navegador repete uma busca sem ir ao backend.
- **Sem o cache do nginx.** O Static Site não tem o `proxy_cache` nem os limites por IP do nginx do frontend; os limites por IP do backend (`RATE_LIMIT_*`) continuam valendo (seção 3.1).
