# Arquivos publicados do painel

Estes são os arquivos que o host (Cloudflare) serve em `painel.agenciabarauna.com.br`, idênticos à produção:
- `index.html`: aponta para `painel/app.<hash>.js` e `painel/styles.<hash>.css` no bucket público do Supabase.
- `preview.html`: abre as prévias de site do bucket `previas` num iframe sandbox.

Para publicar uma versão nova: subir os arquivos versionados no bucket `painel` (ver CLAUDE.md), trocar o hash no `index.html`
desta pasta e publicar esta pasta no Cloudflare. Se o Cloudflare Pages estiver ligado a este repositório com esta pasta como
diretório de saída, basta o commit e o push.
