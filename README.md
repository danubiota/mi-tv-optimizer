# Mi TV Optimizer

Painel local para **Windows** feito para otimizar **Xiaomi Mi Box 3**, **Mi Box 4 / S** e **Mi TV Stick** pela rede Wi-Fi, sem precisar instalar Python ou Node.js no computador.

## Como usar

1. Dê um **duplo clique** em `Iniciar-MiOptimizer.bat`.
2. O painel abrirá automaticamente no navegador em `http://127.0.0.1:8765`.
3. Se o ADB ainda não estiver instalado no seu PC, clique no botão **Instalar ADB Oficial (Google)** no topo do painel.
4. Na **primeira vez** em cada aparelho (Mi Box 3, Mi Box 4, Mi Stick):
   - Abra *Configurações > Preferências do dispositivo > Sobre* e clique **7 vezes** em **Versão (Build)**.
   - Volte, entre em *Opções do desenvolvedor* e ative **Depuração USB** (e **Depuração pela rede**, se aparecer).
5. No painel do PC, clique em **Escanear** (ou informe o IP da TV manualmente) e clique em **Conectar**.
6. Aceite o aviso *"Sempre permitir a partir deste computador"* na tela da TV (apenas uma vez).

## O que o programa faz com segurança

- **Modo Seguro e 100% Reversível (`pm disable-user`)**: desativa bloatware, telemetria e anúncios da Xiaomi/Google mantendo a restauração garantida em qualquer versão do Android (incluindo Android 8 na Mi Box 3).
- **Recursos protegidos por padrão**: **Google Play Store**, **Chromecast integrado** e **Pesquisa por Voz / Google Assistente** nunca são desativados pelo debloat automático.
- **Otimizações extras**:
  - Aceleração ou desativação das escalas de animação (`0.5x`, `0.25x` ou `0x`).
  - **DNS Privado (AdGuard DNS)** configurado automaticamente apenas em aparelhos compatíveis (**Android 9+**).
  - Limpeza de caches (`pm trim-caches`), limite de processos em segundo plano (recomendado `3` para o Mi Stick 1 GB e `4` para Mi Box 3/4) e desativação de telemetria/varreduras ocultas.
- **Launcher & Apps sem anúncios (opcional por aparelho)**:
  - Baixa diretamente dos releases oficiais do GitHub/GitLab e instala via ADB: **Projectivy Launcher**, **FLauncher** e **SmartTube**.
  - **Trava de segurança do Launcher**: só permite desativar o launcher padrão após confirmar que um launcher alternativo está instalado e ativo no aparelho.
- **Backup automático e Restauração em 1 clique**: salva o estado original antes da primeira alteração em `backups/` e permite voltar tudo ao normal na aba **Backups & Restaurar Tudo**.

## Estrutura de pastas

- `Iniciar-MiOptimizer.bat` — Inicializador de duplo clique.
- `server.ps1` — Motor backend local (HTTP + ADB + scanner de rede paralelo + backups).
- `web/` — Interface web local (`index.html`, `styles.css`, `app.js`).
- `data/` — Catálogo de pacotes (`packages.json`), apps oficiais (`apps.json`) e dispositivos salvos (`devices.json`).
- `tools/` — Onde o `platform-tools` oficial do Google (`adb.exe`) é instalado automaticamente.
- `downloads/` — Cache local dos APKs oficiais baixados.
- `backups/` — Snapshots JSON de restauração por aparelho.
