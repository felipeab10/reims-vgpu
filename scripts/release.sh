#!/usr/bin/env bash
# ==============================================================================
# scripts/release.sh — gera a próxima versão, empacota e publica o Release.
#
# Uso típico (dentro do checkout do fork):
#   ./scripts/release.sh                 # calcula a versão, confirma, empacota, publica
#   ./scripts/release.sh --dry-run       # mostra tudo, não cria tag nem publica
#   ./scripts/release.sh --minor         # força o componente minor
#   ./scripts/release.sh --major         # força o componente major
#   ./scripts/release.sh --tag v2.0.0    # usa uma tag exata, sem inferência
#   ./scripts/release.sh --yes           # não pede confirmação
#
# O que ele faz, em ordem:
#   1. Lê a última tag `v*` e os commits desde então, e sugere a próxima versão
#      (feat/:new: sobem minor; fix/:bug: sobem patch; BREAKING sobe major).
#   2. Confere que os artefatos do pacote existem ANTES de mexer no git: o QEMU,
#      a ROM do device graphics, o pc-bios e o motor `reims-ctl`.
#   3. Empacota no mesmo layout que o appliance consome (ver
#      core/reims_release.py e core/reims_build.py no vhackintosh — os três têm
#      de concordar). O pacote leva `bin/reims-ctl`: sem o motor, a compilação
#      empacotada não sobe VM nenhuma.
#   4. Cria a tag anotada, empurra e publica o Release com o `gh`.
#
# Se algo falhar no meio, a tag local é removida para o repositório não ficar
# com uma tag apontando para um Release que não existe.
#
# Variáveis de ambiente:
#   QEMU_BIN_OVERRIDE=/caminho/qemu-system-x86_64   usa esse QEMU no pacote
#   CTL_BIN_OVERRIDE=/caminho/reims-ctl             usa esse motor no pacote
#   UTIL_BIN_OVERRIDE=/caminho/reims-util           usa esse auxiliar no pacote
#   HELPER_BIN_OVERRIDE=/caminho/reims-vgpu-compile usa esse stage helper no pacote
# ==============================================================================
set -euo pipefail

REPO="felipeab10/reims-vgpu"
ASSET="reims-vgpu-linux-x86_64.tar.gz"
# O stage helper a library inicia de ao lado do QEMU (rt_platform/stage.rs). Só o
# Linux x86_64 é empacotado aqui, então não há sufixo `.exe`.
HELPER_NAME="reims-vgpu-compile"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

say() { printf '%b\n' "$*"; }
die() { printf '%b\n' "${RED}Erro: $*${NC}" >&2; exit 1; }

# O bloco de ajuda do topo do arquivo, sem depender de `sed | sed` (que quebra
# com SIGPIPE sob pipefail e vazava o `set -euo pipefail` no fim).
usage() {
    cat <<'USAGE'
scripts/release.sh — gera a próxima versão, empacota e publica o Release.

Uso típico (dentro do checkout do fork):
  ./scripts/release.sh                 # calcula a versão, confirma, empacota, publica
  ./scripts/release.sh --dry-run       # mostra tudo, não cria tag nem publica
  ./scripts/release.sh --minor         # força o componente minor
  ./scripts/release.sh --major         # força o componente major
  ./scripts/release.sh --patch         # força o componente patch
  ./scripts/release.sh --tag v2.0.0    # usa uma tag exata, sem inferência
  ./scripts/release.sh --yes           # não pede confirmação
  ./scripts/release.sh --skip-push     # empacota e cria SÓ a tag local; não publica

Depois de um `--skip-push`, rodar de novo SEM ele publica a MESMA tag: enquanto
ela não existir no remoto e apontar para o mesmo commit, é reaproveitada em vez
de dar "a tag já existe". Sem terminal (stdin não é um tty) a confirmação é
dispensada; em automação prefira `--yes` para deixar a intenção explícita.

O que ele faz, em ordem:
  1. Lê a última tag `v*` e os commits desde então, e sugere a próxima versão
     (feat/:new: sobem minor; fix/:bug: sobem patch; BREAKING sobe major).
  2. Confere que os artefatos do pacote existem ANTES de mexer no git: o QEMU,
     a ROM do device graphics, o pc-bios e o motor `reims-ctl`.
  3. Empacota no mesmo layout que o appliance consome (ver
     core/reims_release.py e core/reims_build.py no vhackintosh — os três têm
     de concordar). O pacote leva `bin/reims-ctl`: sem o motor, a compilação
     empacotada não sobe VM nenhuma.
  4. Cria a tag anotada, empurra e publica o Release com o `gh`.

Se algo falhar no meio, a tag local é removida para o repositório não ficar
com uma tag apontando para um Release que não existe.

Variáveis de ambiente:
  QEMU_BIN_OVERRIDE=/caminho/qemu-system-x86_64   usa esse QEMU no pacote
  CTL_BIN_OVERRIDE=/caminho/reims-ctl             usa esse motor no pacote
  HELPER_BIN_OVERRIDE=/caminho/reims-vgpu-compile usa esse stage helper no pacote
USAGE
}

DRY_RUN=0
ASSUME_YES=0
FORCED_TAG=""
FORCED_BUMP=""
SKIP_PUSH=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)   DRY_RUN=1; shift ;;
        --yes|-y)    ASSUME_YES=1; shift ;;
        --minor)     FORCED_BUMP="minor"; shift ;;
        --major)     FORCED_BUMP="major"; shift ;;
        --patch)     FORCED_BUMP="patch"; shift ;;
        --tag)       FORCED_TAG="$2"; shift 2 ;;
        --skip-push) SKIP_PUSH=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "opção inválida: $1 (use --help)" ;;
    esac
done

cd "${REPO_ROOT}"

# ------------------------------------------------------------------------------
# 0. Ferramentas e estado do repositório
# ------------------------------------------------------------------------------
command -v git >/dev/null 2>&1 || die "git não encontrado"
git rev-parse --git-dir >/dev/null 2>&1 || die "${REPO_ROOT} não é um repositório git"

if [[ "${DRY_RUN}" -eq 0 && "${SKIP_PUSH}" -eq 0 ]]; then
    command -v gh >/dev/null 2>&1 || die "o 'gh' (GitHub CLI) não está instalado; ele é necessário para abrir o Release"
    gh auth status >/dev/null 2>&1 || die "o 'gh' não está autenticado; rode: gh auth login"
fi

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ "${CURRENT_BRANCH}" != "master" && "${CURRENT_BRANCH}" != "main" && "${DRY_RUN}" -eq 0 ]]; then
    say "${YELLOW}Aviso: você está em '${CURRENT_BRANCH}', não em master/main.${NC}"
    if [[ "${ASSUME_YES}" -eq 0 ]]; then
        if [[ -t 0 ]]; then
            read -r -p "Continuar mesmo assim? [s/N] " _ans
            [[ "${_ans,,}" == "s" || "${_ans,,}" == "y" ]] || die "cancelado pelo usuário"
        else
            say "${YELLOW}  stdin não é um terminal: seguindo sem confirmar.${NC}"
        fi
    fi
fi

# ------------------------------------------------------------------------------
# 1. Última tag e próxima versão
# ------------------------------------------------------------------------------
# A última release é a tag de MAIOR precedência entre as que NÃO são pré-release.
# `--sort=-v:refname` sozinho põe `v1.6.0-test.1` acima de `v1.6.0` (semver: o
# pré-release tem precedência MENOR, então `-v:` o ordena por último e o `head -n1`
# o escolhe como se fosse a mais nova). Foi assim que o script passou a sugerir v1.7.0
# tendo `v1.6.0` publicado. `grep -v` remove pré-release (sufixo após `-`) antes de ordenar.
LAST_TAG="$(git tag -l 'v[0-9]*' | grep -v -- '-[^-]*$' | sort -rV | head -n1 || true)"
if [[ -z "${LAST_TAG}" ]]; then
    # Só há pré-releases (ou nenhuma tag): aí sim vale a maior delas.
    LAST_TAG="$(git tag -l 'v[0-9]*' | sort -rV | head -n1 || true)"
fi
if [[ -z "${LAST_TAG}" ]]; then
    LAST_TAG="v0.0.0"
    say "${YELLOW}Nenhuma tag encontrada; partindo de ${LAST_TAG}.${NC}"
fi
say "${BLUE}▶ Última tag: ${LAST_TAG}${NC}"

if git rev-parse --verify --quiet "${LAST_TAG}^{commit}" >/dev/null; then
    RANGE="${LAST_TAG}..HEAD"
else
    RANGE="HEAD"
fi
COMMITS="$(git log --format='%s%n%b' "${RANGE}" 2>/dev/null || true)"
COMMIT_COUNT="$(git rev-list --count "${RANGE}" 2>/dev/null || echo 0)"

VER="${LAST_TAG#v}"
VER="${VER%%-*}"                      # descarta sufixo tipo -rc1
IFS='.' read -r MAJOR MINOR PATCH <<<"${VER}"
MAJOR="${MAJOR:-0}"; MINOR="${MINOR:-0}"; PATCH="${PATCH:-0}"
[[ "${MAJOR}" =~ ^[0-9]+$ ]] || MAJOR=0
[[ "${MINOR}" =~ ^[0-9]+$ ]] || MINOR=0
[[ "${PATCH}" =~ ^[0-9]+$ ]] || PATCH=0

# Classificação. O fork usa gitmoji (":bug:", ":new:") e também aceita
# Conventional Commits ("fix:", "feat:").
BREAKING=0
HAS_FEAT=0
HAS_FIX=0
# Herestring, e NÃO `printf | grep -q`: com `set -o pipefail`, o `grep -q` sai no
# primeiro casamento, o `printf` leva SIGPIPE e o pipeline inteiro é dado como
# falho — o `if` cai no `else` e TODO commit é classificado como nenhum dos dois.
# Foi exatamente o que fazia 100 commits (com 28 `:bug:`) sugerirem "patch".
if grep -qE 'BREAKING CHANGE|^[a-z]+(\([^)]*\))?!:' <<<"${COMMITS}"; then BREAKING=1; fi
if grep -qE '^(feat|:new:|:sparkles:|:arrow_up:)' <<<"${COMMITS}"; then HAS_FEAT=1; fi
if grep -qE '^(fix|:bug:|:ambulance:)' <<<"${COMMITS}"; then HAS_FIX=1; fi

if [[ -n "${FORCED_BUMP}" ]]; then
    BUMP="${FORCED_BUMP}"
elif [[ "${BREAKING}" -eq 1 ]]; then
    BUMP="major"
elif [[ "${HAS_FEAT}" -eq 1 ]]; then
    BUMP="minor"
elif [[ "${HAS_FIX}" -eq 1 ]]; then
    BUMP="patch"
else
    BUMP="patch"
fi

if [[ -n "${FORCED_TAG}" ]]; then
    NEXT_TAG="${FORCED_TAG}"
    [[ "${NEXT_TAG}" == v* ]] || NEXT_TAG="v${NEXT_TAG}"
else
    case "${BUMP}" in
        major) NEXT_TAG="v$((MAJOR + 1)).0.0" ;;
        minor) NEXT_TAG="v${MAJOR}.$((MINOR + 1)).0" ;;
        patch) NEXT_TAG="v${MAJOR}.${MINOR}.$((PATCH + 1))" ;;
    esac
fi

say ""
say "${CYAN}── Versão ──────────────────────────────────────────────${NC}"
say "  commits desde ${LAST_TAG}: ${COMMIT_COUNT}"
say "  breaking: ${BREAKING} | feat: ${HAS_FEAT} | fix: ${HAS_FIX}"
say "  bump sugerido: ${YELLOW}${BUMP}${NC}  →  ${GREEN}${NEXT_TAG}${NC}"
say "${CYAN}────────────────────────────────────────────────────────${NC}"
say ""

# A tag pode já existir LOCALMENTE por causa de um `--skip-push` anterior: ele
# cria a tag para inspeção e manda rodar de novo sem ele. Se ela ainda NÃO está
# no remoto e aponta para o mesmo commit, reaproveitamos. Sem isso o caminho que
# o próprio script imprime ("para publicar, rode sem --skip-push") morre com
# "a tag já existe", e o usuário tem de apagar a tag na mão.
REUSE_TAG=0
if git rev-parse --verify --quiet "refs/tags/${NEXT_TAG}" >/dev/null; then
    _tag_commit="$(git rev-parse "${NEXT_TAG}^{commit}" 2>/dev/null || true)"
    _head_commit="$(git rev-parse HEAD)"
    # `ls-remote` num remoto inacessível devolve vazio igual a "tag não existe".
    # Tratar os dois casos como o mesmo já apagaria a tag do usuário por engano,
    # então distinguimos a FALHA da AUSÊNCIA.
    _remote_tag="$(git ls-remote --tags origin "refs/tags/${NEXT_TAG}" 2>/dev/null)" || _remote_tag="__ERRO__"
    if [[ "${_remote_tag}" == "__ERRO__" ]]; then
        die "não consegui consultar a origin para saber se ${NEXT_TAG} já foi publicada; sem isso não sei se é seguro reaproveitar a tag local"
    fi
    if [[ -n "${_tag_commit}" ]] \
       && [[ "${_tag_commit}" == "${_head_commit}" ]] \
       && [[ -z "${_remote_tag}" ]]; then
        REUSE_TAG=1
        say "${YELLOW}Aviso: a tag ${NEXT_TAG} já existe localmente (de um --skip-push) e"
        say "ainda não está no remoto, apontando para o mesmo commit. Vou reaproveitá-la.${NC}"
    else
        die "a tag ${NEXT_TAG} já existe. Use --tag para escolher outra, ou --minor/--major."
    fi
fi

# ------------------------------------------------------------------------------
# 2. Artefatos ANTES de qualquer coisa irreversível
# ------------------------------------------------------------------------------
say "${BLUE}▶ Conferindo os artefatos do pacote...${NC}"

# De onde este checkout realmente constrói: o `make qemu` deixa o binário em
# build/qemu/, o install-ctl.sh em ~/.cache/reims-ctl/qemu-build-<plataforma>/,
# e a biblioteca em <target>/dist-vulkan/. A ROM do device do produto graphics é
# `firmware/prebuilt/ReimsGraphics.rom`, embutida no reims-ctl (prebuilt.rs) e
# entregue ao QEMU pelo `romfile`; não existe mais uma `ReimsVgpu.rom` gerada
# pelo build do QEMU (era da geração apple-gfx).
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/reims-ctl"
BUILD_PLATFORM="linux-x86_64"

# Aceita o caminho que o usuário já tem; senão, procura onde o `make qemu` e o
# install-ctl.sh o deixam. O produto graphics constrói o binário em `build/qemu`
# (Makefile, QEMU_BUILD); o install-ctl.sh o deixa em
# `$CACHE/qemu-build-<plataforma>/` antes de instalar; o layout antigo (in-tree,
# em `vendor/qemu/build`) fica como último recurso para checkouts v1.6.
if [[ -z "${QEMU_BIN_OVERRIDE:-}" ]]; then
    # All the places a binary may be, best first: the checkout's own builds,
    # then the install-ctl cache (which may hold an older generation too).
    CANDIDATES=(
        "build/qemu/qemu-system-x86_64"
        "vendor/qemu/build/bin/qemu-system-x86_64"
        "vendor/qemu/build/qemu-system-x86_64"
    )
    while IFS= read -r found; do
        [[ -n "${found}" ]] && CANDIDATES+=("${found}")
    done < <(find "${CACHE_DIR}" -maxdepth 3 -name qemu-system-x86_64 -type f 2>/dev/null || true)
    # Prefer a binary of this generation; a stale apple-gfx build in the cache
    # must not win over a graphics one beside it. If none is graphics, keep the
    # first that exists so the check below can say which generation it is.
    QEMU_BIN=""
    for candidato in "${CANDIDATES[@]}"; do
        if [[ -f "${candidato}" ]] && grep -aq 'reims-graphics-pci' "${candidato}"; then
            QEMU_BIN="${candidato}"
            break
        fi
    done
    if [[ -z "${QEMU_BIN}" ]]; then
        for candidato in "${CANDIDATES[@]}"; do
            if [[ -f "${candidato}" ]]; then
                QEMU_BIN="${candidato}"
                break
            fi
        done
    fi
else
    QEMU_BIN="${QEMU_BIN_OVERRIDE}"
fi

# O produto graphics não gera mais `ReimsVgpu.rom`: a ROM do device é
# `firmware/prebuilt/ReimsGraphics.rom`, que o reims-ctl carrega embutida
# (crates/reims-ctl/src/prebuilt.rs, `GRAPHICS_ROM`) e entrega ao QEMU pelo
# `romfile`. O sinal de geração é o NOME DO DEVICE compilado, como no appliance
# (core/reims_release.py, `_device_of_this_binary`), e não o nome de um arquivo:
# o binário graphics anuncia `reims-graphics-pci`; o da geração v1.6 anuncia
# `apple-gfx-pci`. Empacotar a ROM de outra geração publica uma release que sobe
# a VM com tela preta e nenhum erro.
GRAPHICS_ROM_BIN="firmware/prebuilt/ReimsGraphics.rom"
if [[ -f "${QEMU_BIN}" ]]; then
    if ! grep -aq 'reims-graphics-pci' "${QEMU_BIN}"; then
        if grep -aq 'apple-gfx-pci' "${QEMU_BIN}"; then
            die "o QEMU ${QEMU_BIN} é da geração apple-gfx (v1.6), não do produto graphics: esta release empacota reims-graphics-pci"
        fi
        die "o QEMU ${QEMU_BIN} não anuncia reims-graphics-pci: rode 'make qemu' ou ./scripts/install-ctl.sh antes de publicar"
    fi
    if grep -aq 'reims-vgpu-pci' "${QEMU_BIN}"; then
        die "o QEMU ${QEMU_BIN} traz reims-vgpu-pci junto de reims-graphics-pci: binário híbrido, recusado"
    fi
fi
if [[ ! -f "${GRAPHICS_ROM_BIN}" ]]; then
    say "${RED}Erro: não achei a ROM do device graphics (${GRAPHICS_ROM_BIN}).${NC}"
    say "  Ela é gerada por 'make -C firmware prebuilt' e embutida no reims-ctl;"
    say "  sem ela o device reims-graphics-pci sobe sem firmware e a VM não vê GPU."
    exit 1
fi

# O motor `reims-ctl` vai no bundle. O conjunto QEMU + ROM é o que dá GPU virtual
# à VM, mas quem cria, configura e sobe a VM é o motor — sem ele a ISO instala a
# compilação e ainda assim a VM não inicia, que foi exatamente o sintoma relatado.
# O alvo preferido é o deste checkout: `~/.cargo/bin/reims-ctl` NÃO é usado como
# candidato, porque pode ser de um commit antigo e publicaria um motor fora de
# sincronia com o QEMU empacotado ao lado dele.
CTL_BIN=""
if [[ -n "${CTL_BIN_OVERRIDE:-}" ]]; then
    CTL_BIN="${CTL_BIN_OVERRIDE}"
else
    for candidato in \
        "target/release/reims-ctl" \
        "target/x86_64-unknown-linux-gnu/release/reims-ctl" \
        "${CACHE_DIR}/ctl-target/release/reims-ctl"
    do
        [[ -f "${candidato}" ]] && { CTL_BIN="${candidato}"; break; }
    done
fi

# O stage helper `reims-vgpu-compile` fica ao lado do QEMU, e a library o inicia de
# lá (crates/reims-vgpu-vulkan/src/rt_platform/stage.rs); sem ele a VM sobe sem GPU.
# `make qemu` o deixa em build/qemu/ (Makefile, HELPER), o install-ctl.sh em
# `$CACHE/qemu-build-<plataforma>/` e `$CACHE/qemu-stage` antes de instalar, e o
# `cargo xtask dist` o escreve em <target>/dist-vulkan/bin/. Procuramos, em ordem,
# de junto do QEMU escolhido, do build/qemu, do cache e do dist tree.
HELPER_BIN=""
if [[ -n "${HELPER_BIN_OVERRIDE:-}" ]]; then
    HELPER_BIN="${HELPER_BIN_OVERRIDE}"
else
    for candidato in \
        "$(dirname "${QEMU_BIN}")/${HELPER_NAME}" \
        "build/qemu/${HELPER_NAME}" \
        "target/dist-vulkan/bin/${HELPER_NAME}" \
        "target/x86_64-unknown-linux-gnu/dist-vulkan/bin/${HELPER_NAME}" \
        "${CACHE_DIR}/qemu-build-${BUILD_PLATFORM}/${HELPER_NAME}"
    do
        [[ -f "${candidato}" ]] && { HELPER_BIN="${candidato}"; break; }
    done
    if [[ -z "${HELPER_BIN}" ]]; then
        while IFS= read -r found; do
            [[ -n "${found}" ]] && { HELPER_BIN="${found}"; break; }
        done < <(find "${CACHE_DIR}" -maxdepth 3 -name "${HELPER_NAME}" -type f 2>/dev/null || true)
    fi
fi

# O auxiliar `reims-util` viaja no MESMO pacote do motor. O motor graphics passa
# `--prev-lang` ao auxiliar ao (re)gerar a EFI; publicar só o motor deixava o
# `bin/reims-util` antigo sobreviver à atualização e a VM não subia (foi o defeito
# observado em produção: "unexpected argument '--prev-lang' found").
UTIL_BIN=""
if [[ -n "${UTIL_BIN_OVERRIDE:-}" ]]; then
    UTIL_BIN="${UTIL_BIN_OVERRIDE}"
else
    for candidato in \
        "target/release/reims-util" \
        "target/x86_64-unknown-linux-gnu/release/reims-util" \
        "${CACHE_DIR}/ctl-target/release/reims-util"
    do
        [[ -f "${candidato}" ]] && { UTIL_BIN="${candidato}"; break; }
    done
fi

MISSING=()
[[ -f "${QEMU_BIN}" ]] || MISSING+=("QEMU (${QEMU_BIN})")
[[ -f "${GRAPHICS_ROM_BIN}" ]] || MISSING+=("a ROM do ReimsGraphics (firmware/prebuilt/ReimsGraphics.rom)")
[[ -n "${CTL_BIN}" && -f "${CTL_BIN}" ]] || MISSING+=("o motor reims-ctl (target/release/reims-ctl)")
[[ -n "${UTIL_BIN}" && -f "${UTIL_BIN}" ]] || MISSING+=("o auxiliar reims-util (target/release/reims-util)")
[[ -n "${HELPER_BIN}" && -x "${HELPER_BIN}" ]] || MISSING+=("o stage helper reims-vgpu-compile (target/dist-vulkan/bin/, ou build/qemu/)")
[[ -d "vendor/qemu/pc-bios" ]] || MISSING+=("vendor/qemu/pc-bios/")

if [[ "${#MISSING[@]}" -gt 0 ]]; then
    say "${RED}Erro: artefatos ausentes:${NC}"
    for m in "${MISSING[@]}"; do say "  - ${m}"; done
    say ""
    say "Compile antes de publicar. O construtor deste checkout é o install-ctl.sh,"
    say "que deixa o QEMU e as ROMs prontos no cache:"
    say "  ${GREEN}./scripts/install-ctl.sh --yes${NC}"
    say ""
    say "Ele também instala o motor. Se só o motor estiver faltando:"
    say "  ${GREEN}cargo build --release -p reims-ctl${NC}"
    say "E o auxiliar que acompanha o motor:"
    say "  ${GREEN}cargo build --release -p reims-util${NC}"
    say ""
    say "Depois rode este script de novo: ele encontra o QEMU em"
    say "  build/qemu/qemu-system-x86_64 (make qemu)"
    say "  ${CACHE_DIR}/qemu-build-${BUILD_PLATFORM}/qemu-system-x86_64 (install-ctl.sh)"
    say "o motor em"
    say "  target/release/reims-ctl"
    say "e a ROM do device em"
    say "  firmware/prebuilt/ReimsGraphics.rom (make -C firmware prebuilt)"
    say "e o stage helper em"
    say "  target/dist-vulkan/bin/${HELPER_NAME} (cargo xtask dist)"
    say ""
    say "Para apontar o QEMU na mão: ${GREEN}QEMU_BIN_OVERRIDE=/caminho/qemu-system-x86_64 $0${NC}"
    say "Para apontar o motor na mão: ${GREEN}CTL_BIN_OVERRIDE=/caminho/reims-ctl $0${NC}"
    say "Para apontar o stage helper na mão: ${GREEN}HELPER_BIN_OVERRIDE=/caminho/${HELPER_NAME} $0${NC}"
    say "Para apontar o auxiliar na mão: ${GREEN}UTIL_BIN_OVERRIDE=/caminho/reims-util $0${NC}"
    say ""
    say "Nada foi criado nem publicado (a tag seria ${NEXT_TAG})."
    exit 1
fi
say "  ✓ QEMU: ${QEMU_BIN} ($(du -h "${QEMU_BIN}" | cut -f1))"
say "  ✓ Motor: ${CTL_BIN} ($(du -h "${CTL_BIN}" | cut -f1))"
say "  ✓ Auxiliar: ${UTIL_BIN} ($(du -h "${UTIL_BIN}" | cut -f1))"
say "  ✓ ROM:  ${GRAPHICS_ROM_BIN} (embutida no reims-ctl)"
say "  ✓ Helper: ${HELPER_BIN}"
say "  ✓ pc-bios presente"

if ! "${QEMU_BIN}" --version >/dev/null 2>&1; then
    say "${YELLOW}Aviso: '${QEMU_BIN} --version' falhou; o binário pode não ser executável neste host.${NC}"
fi

if ! "${CTL_BIN}" --version >/dev/null 2>&1 && ! "${CTL_BIN}" --help >/dev/null 2>&1; then
    say "${YELLOW}Aviso: '${CTL_BIN}' não respondeu a --version nem a --help;"
    say "confira se ele é mesmo o motor compilado para este host.${NC}"
fi

if [[ -n "$(git status --porcelain)" ]]; then
    say "${YELLOW}Aviso: há mudanças não commitadas:${NC}"
    git status --short | sed 's/^/    /'
    say "${YELLOW}O binário publicado reflete o diretório de trabalho, mas a tag apontará"
    say "para o último commit. Considere commitar antes.${NC}"
fi

# ------------------------------------------------------------------------------
# 3. Confirmação e empacotamento
# ------------------------------------------------------------------------------
if [[ "${DRY_RUN}" -eq 1 ]]; then
    say ""
    say "${BLUE}▶ --dry-run: pulando empacotamento e publicação.${NC}"
    say "  seria publicada a tag ${GREEN}${NEXT_TAG}${NC} no repo ${REPO}"
    exit 0
fi

if [[ "${ASSUME_YES}" -eq 0 ]]; then
    say ""
    if [[ -t 0 ]]; then
        read -r -p "Criar a tag ${NEXT_TAG} e publicar o Release em ${REPO}? [s/N] " _confirm
        [[ "${_confirm,,}" == "s" || "${_confirm,,}" == "y" ]] || die "cancelado pelo usuário"
    else
        # Sem tty o `read` volta vazio e o script morria com "cancelado pelo
        # usuário" + exit 1: parecia recusa do usuário, mas era falta de
        # terminal. Dizemos o que está acontecendo e seguimos (é uma publicação
        # deliberada; quem não quer isso não roda o script).
        say "${YELLOW}▶ stdin não é um terminal: não há como confirmar, seguindo como --yes.${NC}"
        say "${YELLOW}  Para exigir a confirmação, rode num terminal de verdade.${NC}"
    fi
fi

DIST_TMP="$(mktemp -d)"
TAG_CREATED=0
OUT_TAR="${REPO_ROOT}/${ASSET}"
KEEP_OUT_TAR=0
# A árvore de empacotamento é SEMPRE descartada — são ~481 MB (o binário do QEMU
# mais as OVMF). Já o tarball final é preservado no `--skip-push`, para inspeção.
# As duas coisas moravam no mesmo `cleanup`, e o `trap - EXIT` do `--skip-push`
# desarmava as duas: cada execução deixava um `/tmp/tmp.XXXXXXXXXX` órfão de
# 481 MB. Num tmpfs isso transborda depois de algumas rodadas.
limpa_dist() {
    [[ -n "${DIST_TMP:-}" ]] && rm -rf "${DIST_TMP}"
}
cleanup() {
    local rc=$?
    limpa_dist
    # Se falhamos depois de criar a tag e antes de publicar, desfaz a tag local
    # para não deixar o repositório mentindo sobre o que existe.
    if [[ "${rc}" -ne 0 && "${TAG_CREATED}" -eq 1 ]]; then
        printf '%b\n' "${YELLOW}Limpando: removendo a tag local ${NEXT_TAG} (o Release não foi publicado).${NC}"
        git tag -d "${NEXT_TAG}" >/dev/null 2>&1 || true
    fi
    # Em qualquer saída, o tarball não fica no diretório de trabalho: ele já foi
    # publicado (ou não vai ser), e sobrar sujaria o `git status` da próxima vez.
    if [[ "${KEEP_OUT_TAR}" -eq 0 ]]; then
        rm -f "${OUT_TAR}" "${OUT_TAR}.sha256"
    fi
    exit "${rc}"
}
trap cleanup EXIT INT TERM

say ""
say "${BLUE}▶ Empacotando ${ASSET}...${NC}"

# Mesmo layout que o QEMU instalado pelo install-ctl.sh usa:
#   bin/qemu-system-x86_64
#   bin/reims-vgpu-compile     <- o stage helper, ao lado do QEMU (rt_platform/stage.rs)
#   share/qemu/... (pc-bios)   <- as ROMs padrão do QEMU
#   firmware/prebuilt/ReimsGraphics.rom <- a ROM do device graphics, que o
#                                 reims-ctl embutida entrega pelo `romfile`
# O appliance só precisa copiar esta árvore para o prefixo dele; o QEMU do
# produto graphics não traz `ReimsVgpu.rom` (ela é da geração apple-gfx).
mkdir -p "${DIST_TMP}/vendor/qemu/build/bin"
mkdir -p "${DIST_TMP}/vendor/qemu/build/share/qemu"
mkdir -p "${DIST_TMP}/vm/ovmf"
mkdir -p "${DIST_TMP}/bin"
mkdir -p "${DIST_TMP}/firmware/prebuilt"

cp -a "${QEMU_BIN}" "${DIST_TMP}/vendor/qemu/build/bin/qemu-system-x86_64"

# O stage helper, ao lado do QEMU: a library (link estático) inicia
# reims-vgpu-compile de ao lado do executável do processo (rt_platform/stage.rs),
# como `make qemu` o deixa (Makefile, HELPER). Sem ele o QEMU empacotado sobe a
# VM sem GPU; por isso o MISSING acima recusa publicar sem ele.
cp -a "${HELPER_BIN}" "${DIST_TMP}/vendor/qemu/build/bin/${HELPER_NAME}"
chmod 0755 "${DIST_TMP}/vendor/qemu/build/bin/${HELPER_NAME}"

# O motor, em `bin/reims-ctl`: é onde `core.reims_build` o procura no pacote
# (`PREBUILT_REIMS_CTL_RELS`). O appliance o instala em `~/.cargo/bin`, o mesmo
# diretório que `core.reims_ctl.reims_ctl_bin()` consulta.
cp -a "${CTL_BIN}" "${DIST_TMP}/bin/reims-ctl"
chmod 0755 "${DIST_TMP}/bin/reims-ctl"

# O auxiliar, ao LADO do motor. O `reims-ctl` procura `reims-util` no próprio
# diretório e em `$CARGO_HOME/bin`; empacotar os dois juntos é o que garante que
# a atualização troque o par inteiro, nunca só metade dele.
cp -a "${UTIL_BIN}" "${DIST_TMP}/bin/reims-util"
chmod 0755 "${DIST_TMP}/bin/reims-util"

# Procedência verdadeira do pacote. O appliance reescreve este arquivo ao
# instalar, mas um tarball sozinho não pode mentir sobre o que contém.
{
    echo "project=reims-vgpu"
    echo "release=${NEXT_TAG}"
    echo "commit=$(git rev-parse HEAD)"
    echo "reims_ctl_sha256=$(sha256sum "${CTL_BIN}" | cut -d' ' -f1)"
    echo "reims_util_sha256=$(sha256sum "${UTIL_BIN}" | cut -d' ' -f1)"
    echo "qemu_sha256=$(sha256sum "${QEMU_BIN}" | cut -d' ' -f1)"
} > "${DIST_TMP}/SOURCE-PROVENANCE.txt"

# A ROM do device graphics, no caminho que `core.reims_build.prebuilt_graphics_rom`
# procura e que o reims-ctl repassa ao QEMU pelo `romfile`.
cp -a "${GRAPHICS_ROM_BIN}" "${DIST_TMP}/firmware/prebuilt/ReimsGraphics.rom"

# pc-bios: as ROMs padrão do QEMU (pxe, vgabios, edk2).
if [[ -d "vendor/qemu/pc-bios" ]]; then
    cp -a vendor/qemu/pc-bios/. "${DIST_TMP}/vendor/qemu/build/share/qemu/"
fi

# OVMF: do repositório, se houver; senão do sistema.
if [[ -d vm/ovmf ]] && [[ -n "$(ls -A vm/ovmf 2>/dev/null)" ]]; then
    cp -a vm/ovmf/. "${DIST_TMP}/vm/ovmf/"
elif [[ -d /usr/share/OVMF ]]; then
    say "  (vm/ovmf vazio; usando /usr/share/OVMF)"
    cp -a /usr/share/OVMF/. "${DIST_TMP}/vm/ovmf/"
else
    say "${YELLOW}  Aviso: sem OVMF (nem vm/ovmf nem /usr/share/OVMF); o pacote sairá sem firmware UEFI.${NC}"
fi

[[ -f vm/boot-x86.sh ]] && cp -a vm/boot-x86.sh "${DIST_TMP}/vm/"

tar -czf "${OUT_TAR}" -C "${DIST_TMP}" .
sha256sum "${ASSET}" > "${OUT_TAR}.sha256"

say "  ✓ ${ASSET} ($(du -h "${OUT_TAR}" | cut -f1))"
say "  ✓ ${ASSET}.sha256"

# Sanidade: o tarball contém o que o appliance procura? Publicar um pacote
# incompleto cria uma release que só falha na mão do usuário.
# Uma listagem só, em memória: `tar | grep -q` fecha o pipe no primeiro match e
# o `tar` morre com SIGPIPE, que sob `pipefail` viraria falha do script.
TAR_LIST="$(tar -tzf "${OUT_TAR}")" || die "não consegui listar o tarball gerado"

for esperado in \
    'vendor/qemu/build/bin/qemu-system-x86_64' \
    'vendor/qemu/build/bin/reims-vgpu-compile' \
    'firmware/prebuilt/ReimsGraphics.rom' \
    'vendor/qemu/build/share/qemu/' \
    'bin/reims-ctl' \
    'bin/reims-util' \
    'SOURCE-PROVENANCE.txt'
do
    if [[ "${TAR_LIST}" != *"${esperado}"* ]]; then
        die "o tarball gerado não contém ${esperado}"
    fi
done

# ------------------------------------------------------------------------------
# 4. Tag, push e Release
# ------------------------------------------------------------------------------
say ""
if [[ "${REUSE_TAG}" -eq 1 ]]; then
    say "${BLUE}▶ Reaproveitando a tag anotada ${NEXT_TAG} (já existia, ainda não publicada)...${NC}"
    # NÃO marcamos TAG_CREATED: a tag é anterior a esta execução, então uma
    # falha no meio não deve apagá-la — isso deixaria o repositório num estado
    # diferente do que estava antes de rodar.
else
    say "${BLUE}▶ Criando a tag anotada ${NEXT_TAG}...${NC}"
    git tag -a "${NEXT_TAG}" -m "Reims vGPU ${NEXT_TAG}"
    TAG_CREATED=1
fi

if [[ "${SKIP_PUSH}" -eq 0 ]]; then
    say "${BLUE}▶ Empurrando a tag para origin...${NC}"
    git push origin "${NEXT_TAG}"
fi

# `--skip-push` significa "não toque no remoto": pular só o `git push` deixava
# o `gh release create` publicar de verdade — foi assim que ele criou Releases
# de teste indesejadas. Aqui ele para antes de qualquer escrita remota.
if [[ "${SKIP_PUSH}" -eq 1 ]]; then
    say ""
    say "${YELLOW}▶ --skip-push: parei antes de qualquer escrita no remoto.${NC}"
    if [[ "${REUSE_TAG}" -eq 1 ]]; then
        say "  Tag local reaproveitada: ${GREEN}${NEXT_TAG}${NC} (não empurrada)"
    else
        say "  Tag local criada: ${GREEN}${NEXT_TAG}${NC} (não empurrada)"
    fi
    say "  Pacote:           ${OUT_TAR} (mantido neste diretório)"
    say "  ${CYAN}Nenhum Release foi publicado.${NC}"
    say ""
    say "Para publicar de verdade, rode sem --skip-push:"
    say "  ./scripts/release.sh --tag ${NEXT_TAG}"
    TAG_CREATED=0
    # Sem publicação: a tag é local e o pacote fica para inspeção.
    # Só o DESCARTE DO TARBALL é cancelado; a árvore de empacotamento continua
    # sendo limpa, senão cada `--skip-push` deixaria 481 MB em `/tmp`.
    KEEP_OUT_TAR=1
    limpa_dist
    trap - EXIT
    exit 0
fi

say "${BLUE}▶ Publicando o Release ${NEXT_TAG} em ${REPO}...${NC}"
gh release create "${NEXT_TAG}" "${OUT_TAR}" "${OUT_TAR}.sha256" \
    --repo "${REPO}" \
    --title "Reims vGPU ${NEXT_TAG} (x86_64 Linux)" \
    --notes "Binários pré-compilados do Reims vGPU (QEMU com o device reims-graphics-pci).

Linux x86-64. Carrega o Vulkan em runtime via dlopen(\"libvulkan.so.1\"),
então o mesmo binário serve em qualquer host com Vulkan 1.2+.

Conteúdo do pacote:
  vendor/qemu/build/bin/qemu-system-x86_64   QEMU com reims-graphics-pci
  vendor/qemu/build/bin/reims-vgpu-compile   stage helper, iniciado ao lado do QEMU
  firmware/prebuilt/ReimsGraphics.rom        ROM do device (embutida no reims-ctl)
  vendor/qemu/build/share/qemu/              pc-bios do QEMU
  vm/ovmf/                                   firmware UEFI
  bin/reims-ctl                              motor que cria e sobe a VM
  bin/reims-util                             auxiliar que (re)gera a EFI
  SOURCE-PROVENANCE.txt                      release, commit e sha256 dos binários

O appliance (vhackintosh) baixa este asset automaticamente:
  appliance/build-iso.sh --release ${NEXT_TAG}

E o item \"Atualizar reims-vgpu\" da TUI instala este mesmo pacote em runtime,
sem recompilar." \
    || die "falha ao publicar o Release ${NEXT_TAG}"

# Publicado: a tag não deve mais ser desfeita em caso de saída normal.
# (O tarball é removido pelo trap, que roda em toda saída.)
TAG_CREATED=0

say ""
say "${GREEN}✔ Release ${NEXT_TAG} publicada.${NC}"
say "  ${CYAN}https://github.com/${REPO}/releases/tag/${NEXT_TAG}${NC}"
say ""
say "Para usar esta versão na ISO:"
say "  cd /home/felipeab10/vhackintosh && sudo ./appliance/build-iso.sh --release ${NEXT_TAG}"
