# Docker-Skill

Uma skill do [Claude Code](https://code.claude.com): reduz o tempo de build
Docker/BuildKit e endurece imagens para produção. É carregada automaticamente
ao editar um `Dockerfile`/`docker-compose.yml`, quando um build "parece
lento", ou antes de subir um container para produção.

*(Read in [English](README.md).)*

## Por que isso existe

Um build real quebrou de três formas numa única sessão — uma versão de
imagem-base sem pin, um pin `git clone --depth 1 && checkout <sha>` que só
funcionava por acidente, um script de caminho relativo que falhava em
silêncio sem erro — e, depois de corrigido, ainda levava 52 minutos a frio.
Só a limpeza de cache (cache mounts do BuildKit, ordem de camadas,
`.dockerignore`, tamanho do GC) derrubou o build seguinte para **18
segundos**, sem mudar nenhum código. Toda regra nesta skill é ou algo medido
num build real, ou uma afirmação com fonte oficial e data de verificação —
veja a tabela "Explicitly unverified" em `SKILL.md` para o que ainda não está
100% confirmado.

## O que tem dentro

| Arquivo | Cobre |
|---|---|
| `SKILL.md` | Navegação, como criar um ambiente Docker do zero (inferir do repositório, perguntar pouco, separar dev de produção, verificar em vez de perguntar), a lição mais importante para builds já existentes (medir antes de otimizar), um checklist rápido e um exemplo real de aplicação. Carrega primeiro. |
| `scaffolding-from-zero.md` | Profundidade total por trás da fase de scaffolding: tabelas completas de sinais (todo gerenciador de pacotes, todo framework coberto), mecânica de merge/watch do Compose, detalhe de monorepo/CI, o algoritmo de reconciliação brownfield, floors de versão. |
| `dev-speed.md` | Velocidade de build: ordem de camadas, cache mounts do BuildKit (e as duas formas de anulá-los sem perceber), higiene de `.dockerignore` além do óbvio, como pinar referências upstream corretamente, posição do `COPY` em multi-stage, `.dockerignore` com contexto compartilhado (por-Dockerfile e allowlist), tamanho do GC e como verificar que ele foi aplicado, instalação de pacotes no tamanho certo, `ninja` para builds de extensão nativa/CUDA. |
| `production-hardening.md` | Produção: usuário non-root (e as pegadinhas específicas de GPU sob ele), multi-stage builds, camadas de imagem CUDA, secrets (`--mount=type=secret`, nunca `ARG`/`ENV`), pin por digest, scanning de vulnerabilidade, SBOM/provenance, `HEALTHCHECK`, tamanho de imagem, exposição de GPU (CDI vs. runtime legado), filesystem read-only, lockfiles, builds multi-plataforma. |
| `scripts/audit_dockerfile.py` | Uma auditoria mecânica, sem dependências, sobre um ou mais Dockerfiles — pega a fatia realmente grep-ável do checklist: flags de cache contraditórias, pins de clone raso frágeis, nomes de `ARG`/`ENV` com cara de secret, tags flutuantes/sem digest, `USER`/`HEALTHCHECK` ausentes, e duas checagens de ordem de instruções (um install atrás de um `COPY` do código, no mesmo estágio ou num estágio-pai). É consultivo, não substitui Trivy/Grype/Docker Scout. |
| `scripts/audit_compose.py` | Auditoria somente-leitura do projeto Compose renderizado, atrás de volumes que se acumulam ou ficam desatualizados: volumes anônimos, um `VOLUME` de imagem que nada monta (postgres, redis, ...), um diretório de dependências escondido por um bind mount, um volume nomeado de dependências que nada reinstala, um caminho de watch dentro de um bind mount. |
| `scripts/deps-guard.sh` | Um modelo copiado para o seu projeto como `ENTRYPOINT` do estágio de dev. Reinstala as dependências quando o lockfile muda, na subida e, opcionalmente, com o container rodando, para que o ambiente de dev continue batendo com o lockfile sem ninguém rodar comando. A configuração por ecossistema (Node, PHP, Python, Ruby, Elixir, e por que Go/Rust/JVM/.NET não precisam de nada) está em `scaffolding-from-zero.md`. |
| `scripts/cache_report.py` | Relatório somente-leitura de *por que* o cache do BuildKit está grande: agrupa os registros de `docker buildx du` pela instrução que os criou e ordena por bytes, sinalizando camadas `COPY` de árvore inteira que carregam mais que código-fonte e camadas de install recriadas sob muitas cadeias de pais. |

Imagens de GPU/ML (CUDA, PyTorch) têm ressalvas próprias espalhadas pelo
conteúdo — isso nasceu do playbook de uma imagem CUDA 13 + PyTorch + extensão
compilada da fonte de um projeto real, mas toda regra geral de Docker/BuildKit
aqui vale para qualquer linguagem ou stack.

## Instalação

Não precisa de `git clone` — o instalador baixa a skill direto do GitHub. Os
dois scripts suportam instalação global (vale pra toda sessão do Claude Code
na máquina, é o padrão) ou por projeto (só este repositório, `--project` /
`-Project`), e recusam sobrescrever uma instalação existente a menos que
você passe a flag de força.

**macOS / Linux / WSL:**

```sh
curl -fsSL https://raw.githubusercontent.com/fabricandosuaideia/Docker-Skill/main/install.sh | bash
```

Instala em `~/.claude/skills/docker-image-playbook`. Com flags — repare no
`-s --`, obrigatório ao usar pipe pro bash:

```sh
curl -fsSL .../install.sh | bash -s -- --project   # ./.claude/skills/docker-image-playbook
curl -fsSL .../install.sh | bash -s -- --force      # sobrescreve uma instalação existente
curl -fsSL .../install.sh | bash -s -- --uninstall  # remove, sem precisar baixar nada
curl -fsSL .../install.sh | bash -s -- --version 1.2.1  # uma versão lançada, não a ponta da branch
```

**Windows (PowerShell 5.1+, já vem no Windows 10 em diante):**

```powershell
irm https://raw.githubusercontent.com/fabricandosuaideia/Docker-Skill/main/install.ps1 | iex
```

A forma com pipe não aceita parâmetros. Para `-Project`, `-Force` ou
`-Uninstall`, baixe o script primeiro:

```powershell
irm https://raw.githubusercontent.com/fabricandosuaideia/Docker-Skill/main/install.ps1 -OutFile install.ps1
./install.ps1 -Project -Force
```

O `install.sh` também roda direto no Windows se você tiver Git Bash ou WSL,
como alternativa ao `install.ps1`.

**Fixando uma versão.** Sem versão, os dois instaladores pegam a ponta da
`main`. As versões lançadas são tags do git (`v1.2.1`, listadas no
[`CHANGELOG.md`](CHANGELOG.md) e na página de Tags do repositório): passe
`--version 1.2.1` (`-Version 1.2.1` no Windows), ou defina
`DOCKER_SKILL_VERSION=1.2.1`, que funciona também na forma com pipe
`irm ... | iex`. O instalador baixa essa tag e se recusa a instalar se o
`SKILL.md` dela declarar outra versão. Fixar versão exige 1.2.0 ou mais nova
— tags anteriores têm outro conjunto de arquivos; para elas, faça
`git checkout v1.0.0` num clone e rode `./install.sh`.

Se já existir uma sessão do Claude Code aberta, ela pega uma instalação
global sob `~/.claude/skills/` ao vivo, sem precisar reiniciar — desde que
esse diretório já existisse quando a sessão começou. Um `.claude/skills/` de
projeto totalmente novo precisa reiniciar a sessão para ser observado.

**Trabalhando na skill em si:** rode qualquer um dos scripts de dentro de um
clone deste repositório (`./install.sh`, sem pipe) e ele instala sua cópia
local em vez de baixar — editar um arquivo e rodar `./install.sh --force`
de novo pega a edição sem round-trip de rede. Essa detecção de cópia local só
acontece quando o script é executado de um arquivo em disco; via pipe
(`curl | bash` / `irm | iex`) não existe cópia local pra ler, então ele
sempre baixa.

**Cobertura de plataforma:** `install.sh` usa só construções compatíveis com
POSIX/bash 3.2 (arrays, `${BASH_SOURCE[0]}`, `cp -R`, um `usage()` sem
`sed`, glob simples em vez de `find -quit`) de propósito, para rodar sem
alteração no toolchain BSD padrão do macOS — todos os caminhos (instalação
local, instalação via download, `--force`, `--project`, `--uninstall`, a
proteção de sobrescrita não-interativa, um download que falha) foram
testados executando de verdade, mas só em Linux/WSL2 até agora, não em
macOS real. O `install.ps1` também foi testado executando de ponta a ponta,
só que em PowerShell 7 (`pwsh`) rodando em Linux, não no Windows PowerShell
5.1 num Windows real — os dois são parecidos mas não idênticos. Se rodar em
uma plataforma ainda não verificada, abra uma issue de qualquer forma —
sucesso ou falha, os dois ajudam.

## Como usar

O Claude Code carrega a skill automaticamente quando é relevante (editando um
Dockerfile, um build falhando ou parecendo lento, subindo um container) —
nada para invocar manualmente. Para rodar os scripts você mesmo:

```sh
python3 ~/.claude/skills/docker-image-playbook/scripts/audit_dockerfile.py Dockerfile
python3 ~/.claude/skills/docker-image-playbook/scripts/audit_compose.py  # volumes que se acumulam ou ficam velhos
python3 ~/.claude/skills/docker-image-playbook/scripts/cache_report.py   # por que o cache de build está grande?
```

## Mantendo isso atualizado

O ecossistema Docker/BuildKit/NVIDIA muda rápido o bastante para um fato
aqui dentro ficar desatualizado em um ciclo de release — a própria skill
documenta um exemplo real disso (o padrão de exposição de GPU da NVIDIA
mudando por baixo dos panos entre duas versões do toolkit). Correções e
adições são bem-vindas como issues ou PRs, principalmente do tipo "isso
ficou desatualizado, aqui está a fonte oficial atual".

## Licença

[MIT](LICENSE)
