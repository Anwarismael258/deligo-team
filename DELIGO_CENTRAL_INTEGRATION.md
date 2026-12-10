# DeliGo Central — camada corporativa de integração

O DeliGo Central é o único produto administrativo do ecossistema DeliGo Triunfal, Lda. As aplicações DeliGo, SARCA, DeliGo Market, Comunhão, Mestre24 e ExploreMoz mantêm os seus dados operacionais; o HQ fornece identidade, controlo, auditoria, suporte, eventos, finanças e métricas corporativas.

## Catálogo e identidade

`hq.platforms` é o registo corporativo. Os códigos estáveis são `DELIGO`, `SARCA`, `DELIGO_MARKETING`, `COMUNHAO`, `MESTRE24` e `EXPLOREMOZ`. O slug legado `taomoz` é mantido apenas para não quebrar o DeliGo Market já existente.

Uma Conta Triunfal é uma única identidade em `auth.users` e `core.profiles`. A participação por produto é registada em `core.user_app_memberships` e os papéis em `core.user_roles`, ligados a `core.apps` e `core.roles`. A visão `hq.global_user_platforms_v1` é a base segura para o perfil corporativo de utilizador.

## Eventos, auditoria e finanças

A migration `388_hq_corporate_platform_integration_layer.sql` cria:

- `hq.platform_events`: stream corporativo idempotente para atividade operacional;
- `hq.platform_financial_events`: leitura financeira consolidada por plataforma;
- `hq.central_daily_metrics`: métricas agregadas, evitando consultas pesadas nos dashboards;
- `hq.platform_notification_requests`: pedidos de envio sujeitos a aprovação;
- `hq_ingest_platform_event_v1` e `hq_ingest_platform_financial_event_v1`: contratos de ingestão exclusivos de `service_role`.

Cada evento inclui plataforma, origem, tipo, entidade, utilizador/actor quando aplicável, instante e payload limitado. O payload não deve conter palavras-passe, tokens, documentos KYC ou outros segredos. A auditoria administrativa continua em `hq.audit_logs` e em `core.audit_logs`.

A migration `389_hq_platform_event_adapters.sql` liga o stream automaticamente aos domínios existentes: `public.order_events` (DeliGo), `sarca.trip_events` e viagens concluídas, `taomoz.orders`, `comunhao.churches`, `comunhao.memberships`, `comunhao.church_subscriptions`, `mestre24.service_requests` e `mestre24.subscription_cycles`. Todos usam uma chave de origem idempotente: repetir uma alteração não duplica eventos no HQ.

O HQ expõe a leitura autorizada através de `GET /api/activity`, com filtro opcional `?platform=deligo`, `sarca`, `taomoz`, `comunhao` ou `mestre24`. A rota aplica o escopo do colaborador antes de devolver eventos.

## KYC corporativo único

`hq.platform_kyc_cases` é a fila central de KYC para DeliGo, SARCA, DeliGo Market, Comunhão e Mestre24. Ela armazena a referência de origem, o tipo de sujeito, o estado, a razão de decisão e apenas referências privadas a documentos. A Central abre documentos por URLs assinados temporários, sem tornar os buckets públicos.

`GET /api/kyc` lista a fila com filtros por `platform` e `status`. `PATCH /api/kyc` aceita `approve`, `reject`, `suspend` e `correction`; as três últimas exigem motivo e toda decisão é guardada em `hq.audit_logs`. A alteração é propagada para o domínio de origem: perfis DeliGo, documentos/perfil SARCA, vendedores DeliGo Market, igrejas Comunhão ou profissional Mestre24. ExploreMoz permanece preparado no catálogo e entrará na mesma fila quando tiver backend operacional.

## Command Center e pesquisa global

`GET /api/command-center` fornece indicadores consolidados de GMV, receita de comissão, operações do dia, KYC pendente, suporte e pedidos de comunicação, além do Live Feed alimentado por `hq.platform_events`. A Home consulta esta rota a cada 15 segundos enquanto está aberta; relatórios históricos continuam a usar agregações, não Realtime.

`GET /api/global-search?q=` pesquisa a Conta Triunfal por nome, telefone ou email e devolve apenas as memberships, papéis, KYC e atividade permitidos pelo escopo do colaborador. O atalho “Pesquisar em toda a Central” usa esta rota. Dados financeiros sensíveis e documentos privados permanecem fora desta pesquisa geral.

## Integração por plataforma

| Plataforma | Integração já existente | Próximo adaptador operacional |
| --- | --- | --- |
| DeliGo | Operações, restaurantes, estafetas, suporte e campanhas no HQ | emitir pedidos/entregas e comissão para o stream corporativo |
| SARCA | Dashboard, motoristas e segurança | emitir viagens, estados e comissão de viagem |
| DeliGo Market | KYC, produtos, pedidos, disputas e levantamentos | emitir vendas, envios e comissão de marketplace |
| Comunhão | Igrejas, subscrições e notificações | emitir adesões, eventos e pagamentos permitidos |
| Mestre24 | KYC, profissionais, pedidos, subscrições, denúncias e avaliações | emitir pedidos e ciclos de subscrição |
| ExploreMoz | Registado no catálogo como planeado, sem backend operativo | criar app/backend e ligar parceiros, locais e reservas |

## Segurança e próximas fases

As aplicações não recebem credenciais de serviço. Cada adaptador de backend usa `service_role` no servidor/Edge Function para chamar os RPCs idempotentes. O HQ aplica RBAC por plataforma e mantém URLs de KYC assinadas.

As próximas fases são ligar os adaptadores a eventos reais de cada app, consolidar pagamentos após a chegada das APIs oficiais e expor no HQ as filas globais de KYC, denúncias, métricas, pesquisa e mapa operacional conforme permissões.

## DeliGo Pay — carteira autónoma do ecossistema

DeliGo Pay é uma aplicação financeira autónoma da DeliGo Triunfal, Lda. Qualquer pessoa pode criar a sua conta directamente na aplicação, sem precisar de ter conta prévia noutra plataforma. A identidade continua a ser a Conta Triunfal partilhada em `auth.users` e `core.profiles`; a participação em cada produto é registada separadamente em `core.user_app_memberships`.

A base financeira já possui uma carteira global por utilizador: `payments.ensure_global_user_wallet` cria/resolve a carteira MZN com `app_id IS NULL`, usando `core.resolve_canonical_user_id` para respeitar identidades telefónicas associadas. O saldo e os movimentos pertencem a `payments.wallet_accounts` e `payments.wallet_ledger_entries`; nenhuma aplicação deve criar uma cópia do saldo ou escrever directamente nesses valores.

O registo de uma nova identidade Auth já dispara os triggers centrais que sincronizam `core.profiles`, resolvem a identidade telefónica e garantem a carteira global. O endpoint `POST /functions/v1/deligo-pay-account` valida a sessão, cria apenas a membership DeliGo Pay em falta e devolve o saldo da carteira global. Memberships suspensas não são reactivadas pelo endpoint.

### QR e pagamentos entre pessoas/comerciantes

Ainda não existe tabela nem função de QR de pagamentos no backend. A próxima implementação deverá criar tokens QR opacos associados à carteira global, resolução do destinatário e uma operação de transferência atómica com chave de idempotência, dois lançamentos equilibrados no ledger, confirmação explícita do pagador e comprovativo. O QR identifica o destinatário; nunca transporta fundos nem autoriza sozinho uma transacção.

### PaySuite

A configuração actual do provider PaySuite no projecto staging permanece em sandbox e desactivada, com validação de webhook pendente. A DeliGo Pay deve ser adicionada à lista de aplicações suportadas, mas o provider só deve ser activado depois de credenciais, contratos, callbacks, reconciliação e liquidação serem validados. Nenhum segredo PaySuite pode ser incluído em aplicações móveis.

## DeliGo Pay QR payment foundation — staging implementation (2026-12-10)

Migration source: `supabase/migrations/20261210213000_deligo_pay_qr_wallet_foundation.sql`. Applied to Deligo-Platform-Staging.

Adds `payments.qr_payment_codes` with opaque 256-bit random QR tokens stored only as SHA-256 hashes, wallet/owner binding, personal and merchant QR types, optional expiry and revocation.

Authenticated RPCs:
- `public.deligo_pay_get_wallet_summary()` — creates/ensures active DeliGo Pay membership and returns the canonical global MZN wallet.
- `public.deligo_pay_create_qr(p_qr_type,p_label,p_expires_at)` — creates a personal or merchant QR payload. Raw token is returned only once.
- `public.deligo_pay_resolve_qr(p_token)` — resolves recipient display name and merchant label without exposing account identifiers.
- `public.deligo_pay_pay_qr(p_token,p_amount_minor,p_idempotency_key)` — atomic wallet-to-wallet transfer; locks both wallets in deterministic order, checks funds, updates both cached balances, inserts a balanced event group, payment transaction and two append-only ledger entries, and saves an idempotent response.
- `public.deligo_pay_revoke_qr(p_qr_id)` — owner-only QR revocation.

Security: QR table RLS is enabled and client table privileges are revoked. Internal helpers are not executable by client roles. Public RPCs are granted only to authenticated. Negative tests confirmed unauthenticated create/resolve/pay calls fail. Staging currently has zero generated QR records and no funds were moved.

Money amounts are integer MZN minor units (100 minor units = 1 MZN). The app should display the amount as MZN and never treat the QR token as payment authorization.

Production gates remain: end-to-end test with two controlled accounts, transaction limits and KYC/risk policy, QR scan UX, fresh confirmation/PIN, security review, partner/legal approval, and PaySuite integration for external top-ups/withdrawals. Internal QR wallet transfers do not route through PaySuite.

### Rollback-only integration test

Test source: `supabase/tests/deligo_pay_qr_wallet_test.sql`.

Executed successfully against staging in a single transaction followed by `ROLLBACK`. It used two distinct existing auth identities, temporarily set a test balance inside the transaction, created a merchant QR, resolved it as the payer, processed an internal transfer, verified sender/recipient balances, verified exactly two ledger entries and one financial event group, retried the same idempotency key and confirmed the same transaction ID was returned. The entire test transaction was rolled back; no test QR, test balance, transaction or ledger rows were persisted.
