#!/usr/bin/env bash
# update-xray.sh — Установка и обновление кастомного ядра Xray для Remnanode (Docker)
# Использование: update-xray [install|version|enable|disable|remove|check|status|logs|update-script|uninstall]

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

VERSION="1.1.1"
SCRIPT_REPO_URL="https://raw.githubusercontent.com/sooqa1nya/update-xray/master/update-xray.sh"

INSTALL_DIR="/opt/update-xray"
SCRIPT_NAME="update-xray.sh"
SCRIPT_PATH="${INSTALL_DIR}/${SCRIPT_NAME}"
CONFIG_FILE="${INSTALL_DIR}/config.env"
LOG_DIR="${INSTALL_DIR}/logs"
INSTALLED_FILE="${INSTALL_DIR}/.installed"
SYMLINK_PATH="/usr/local/bin/update-xray"
LOG_MAX_BYTES=5242880
LOG_CATEGORY="system"
SCRIPT_RUN_PATH="$(readlink -f "$0")"
CLI_CMD="${1:-}"
NO_LOGS=false
ASSUME_YES=false

# Путь к бинарнику ядра внутри контейнера (куда пробрасывается файл)
CONTAINER_XRAY_PATH="/usr/local/bin/xray"

# Значения по умолчанию (совпадают с прежним скриптом update-xray.sh)
XRAY_REPO="Jolymmiles/Xray-core"            # GitHub-репозиторий с кастомным ядром
XRAY_DIR="/opt/remnanode/custom-xray"       # директория, куда кладётся бинарник xray
DOCKER_DIR="/opt/remnanode"                 # директория с docker-compose.yml
ASSET_NAME="Xray-linux-64"                  # имя файла-ассета в релизе
XRAY_VERSION="latest"                       # latest | тег релиза (например v25.1.1)

# ============== ЦВЕТА И TUI ==============
if [[ -t 0 && -t 1 ]]; then
    RED=$'\e[31m'
    GREEN=$'\e[32m'
    YELLOW=$'\e[33m'
    GRAY=$'\e[37m'
    LIGHT_GRAY=$'\e[90m'
    CYAN=$'\e[36m'
    RESET=$'\e[0m'
    BOLD=$'\e[1m'
    UI_SEL_BG=$'\e[48;5;22m\e[97m'
else
    RED=""; GREEN=""; YELLOW=""; GRAY=""; LIGHT_GRAY=""; CYAN=""; RESET=""; BOLD=""; UI_SEL_BG=""
fi

_ui_interactive() {
    [[ -t 0 && -t 1 && "${TERM:-dumb}" != "dumb" ]]
}

_UI_SPIN_PID=""
_UI_SPIN_T0=0
_UI_SPIN_ON=0
UI_LAST_ELAPSED=""

ui_spin_start() {
    local msg="$1"
    ui_spin_stop
    _UI_SPIN_T0=$SECONDS
    _UI_SPIN_ON=1
    log_write "INFO" "$msg"
    if ! _ui_interactive; then
        echo -e "${GRAY}[INFO]${RESET} $msg"
        return 0
    fi
    (
        local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 t0=$SECONDS
        while true; do
            printf '\r\e[2K%s%s%s %s %s%dс%s' "$CYAN" "${frames[i]}" "$RESET" "$msg" "$LIGHT_GRAY" $((SECONDS - t0)) "$RESET"
            i=$(( (i + 1) % 10 ))
            sleep 0.1
        done
    ) &
    _UI_SPIN_PID=$!
    printf '\e[?25l'
}

ui_spin_stop() {
    if [[ -n "$_UI_SPIN_PID" ]]; then
        kill "$_UI_SPIN_PID" 2>/dev/null || true
        wait "$_UI_SPIN_PID" 2>/dev/null || true
        _UI_SPIN_PID=""
        printf '\r\e[2K\e[?25h'
    fi
    if [[ "$_UI_SPIN_ON" == "1" ]]; then
        UI_LAST_ELAPSED=$(( SECONDS - _UI_SPIN_T0 ))
        _UI_SPIN_ON=0
    fi
}

trap 'ui_spin_stop; if [[ -t 0 ]]; then stty echo 2>/dev/null; printf "\e[?25h"; fi' EXIT

# ============== ЛОГИРОВАНИЕ ==============
_LOG_ROTATED=false

_log_rotate() {
    local f
    for f in update error system; do
        if [[ -f "${LOG_DIR}/${f}.log" && $(stat -c %s "${LOG_DIR}/${f}.log" 2>/dev/null || echo 0) -gt $LOG_MAX_BYTES ]]; then
            mv -f "${LOG_DIR}/${f}.log" "${LOG_DIR}/${f}.log.1" 2>/dev/null || true
        fi
    done
}

log_write() {
    local level="$1"
    local message="$2"
    (
        umask 077
        [[ -d "$INSTALL_DIR" ]] || exit 0
        mkdir -p "$LOG_DIR" 2>/dev/null || exit 0
        chmod 700 "$LOG_DIR" 2>/dev/null || true
        [[ "$_LOG_ROTATED" != "true" ]] && _log_rotate
        local clean
        clean=$(printf '%s' "$message" | sed -e $'s/\x1b\\[[0-9;]*m//g' | tr '\n' ' ')
        echo "$(date '+%Y-%m-%d %H:%M:%S') [${level}] ${clean}" >> "${LOG_DIR}/${LOG_CATEGORY}.log"
        if [[ "$level" == "ERROR" || "$level" == "WARN" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') [${level}] [${LOG_CATEGORY}] ${clean}" >> "${LOG_DIR}/error.log"
        fi
    ) 2>/dev/null || true
    _LOG_ROTATED=true
}

print_message() {
    local type="$1"
    local message="$2"
    local color_code="$RESET"
    case "$type" in
        INFO)    color_code="$GRAY" ;;
        SUCCESS) color_code="$GREEN" ;;
        WARN)    color_code="$YELLOW" ;;
        ERROR)   color_code="$RED" ;;
        ACTION)  color_code="$CYAN" ;;
        *)       type="INFO" ;;
    esac
    [[ "$_UI_SPIN_ON" == "1" ]] && ui_spin_stop
    if [[ -n "$UI_LAST_ELAPSED" ]]; then
        if [[ "$type" == "SUCCESS" && "$UI_LAST_ELAPSED" -ge 2 ]]; then
            message="${message} ${LIGHT_GRAY}· ${UI_LAST_ELAPSED}с${RESET}"
        fi
        UI_LAST_ELAPSED=""
    fi
    echo -e "${color_code}[${type}]${RESET} ${message}"
    log_write "$type" "$message"
}

# ============== КОМПОНЕНТЫ TUI ==============
_UI_MENU_KEYS=()
_UI_MENU_LABELS=()
_UI_MENU_STYLES=()
_UI_MENU_FOOTER=()
_UI_MENU_WINDOWED=0
_UI_MENU_TYPED=""
_UI_MENU_WARN=""
_UI_MENU_KW=1
_UI_MENU_DRAWN=0

ui_menu_reset() {
    _UI_MENU_KEYS=()
    _UI_MENU_LABELS=()
    _UI_MENU_STYLES=()
    _UI_MENU_FOOTER=()
}

ui_menu_add() {
    _UI_MENU_KEYS+=("$1")
    _UI_MENU_LABELS+=("$2")
    _UI_MENU_STYLES+=("${3:-}")
}

ui_menu_gap() {
    _UI_MENU_KEYS+=("")
    _UI_MENU_LABELS+=("")
    _UI_MENU_STYLES+=("gap")
}

ui_menu_footer() {
    _UI_MENU_FOOTER+=("$1")
}

_ui_menu_style() {
    case "$1" in
        primary) printf '%s' "${GREEN}${BOLD}" ;;
        warn)    printf '%s' "$YELLOW" ;;
        danger)  printf '%s' "$RED" ;;
        *)       printf '' ;;
    esac
}

_ui_menu_draw() {
    local sel="$1" first="$2" last="$3" final="${4:-0}" total="${#_UI_MENU_KEYS[@]}" i st lines=0 f
    if (( first > 0 )); then
        printf '\r\e[2K   %s↑ выше%s\n' "$LIGHT_GRAY" "$RESET"; lines=$((lines + 1))
    elif (( last < total - 1 || _UI_MENU_WINDOWED )); then
        printf '\r\e[2K\n'; lines=$((lines + 1))
    fi
    for ((i = first; i <= last; i++)); do
        if [[ "${_UI_MENU_STYLES[$i]}" == "gap" ]]; then
            printf '\r\e[2K\n'; lines=$((lines + 1)); continue
        fi
        st=$(_ui_menu_style "${_UI_MENU_STYLES[$i]}")
        local num
        num=$(printf '%*s' "$_UI_MENU_KW" "${_UI_MENU_KEYS[$i]}")
        if (( i == sel )); then
            printf '\r\e[2K %s▸%s %s%s %s. %s %s\n' "${GREEN}${BOLD}" "$RESET" "$UI_SEL_BG" "$BOLD" "$num" "${_UI_MENU_LABELS[$i]}" "$RESET"
        else
            printf '\r\e[2K   %s %s. %s %s\n' "$st" "$num" "${_UI_MENU_LABELS[$i]}" "$RESET"
        fi
        lines=$((lines + 1))
    done
    if (( last < total - 1 )); then
        printf '\r\e[2K   %s↓ ниже%s\n' "$LIGHT_GRAY" "$RESET"; lines=$((lines + 1))
    elif (( _UI_MENU_WINDOWED )); then
        printf '\r\e[2K\n'; lines=$((lines + 1))
    fi
    if (( ! final )); then
        local hint="↑/↓ · Enter · 0/Esc назад" hint_color="$LIGHT_GRAY"
        if [[ -n "$_UI_MENU_WARN" ]]; then
            hint="Нет пункта: ${_UI_MENU_WARN}"; hint_color="$YELLOW"
        elif [[ -n "$_UI_MENU_TYPED" ]]; then
            hint="Ввод: ${_UI_MENU_TYPED}"; hint_color="$GREEN"
        fi
        printf '\r\e[2K\n\r\e[2K   %s%s%s\n' "$hint_color" "$hint" "$RESET"
        lines=$((lines + 2))
        for f in "${_UI_MENU_FOOTER[@]}"; do
            printf '\r\e[2K   %s%s%s\n' "$LIGHT_GRAY" "$f" "$RESET"
            lines=$((lines + 1))
        done
    fi
    _UI_MENU_DRAWN=$lines
}

_ui_menu_next() {
    local i="$1" dir="$2" n="${#_UI_MENU_KEYS[@]}" step
    for ((step = 0; step < n; step++)); do
        i=$(( (i + dir + n) % n ))
        [[ "${_UI_MENU_STYLES[$i]}" != "gap" ]] && { echo "$i"; return; }
    done
    echo "$1"
}

_ui_menu_index_of() {
    local i
    for ((i = 0; i < ${#_UI_MENU_KEYS[@]}; i++)); do
        [[ "${_UI_MENU_STYLES[$i]}" != "gap" && "${_UI_MENU_KEYS[$i],,}" == "${1,,}" ]] && { echo "$i"; return 0; }
    done
    return 1
}

_ui_menu_has_prefix() {
    local k
    for k in "${_UI_MENU_KEYS[@]}"; do
        [[ -n "$k" && "${k,,}" != "${1,,}" && "${k,,}" == "${1,,}"* ]] && return 0
    done
    return 1
}

ui_menu_choose() {
    local __var="$1" init="${2:-}" n="${#_UI_MENU_KEYS[@]}" sel=0 i key rest
    _UI_MENU_TYPED=""; _UI_MENU_WARN=""
    ui_spin_stop
    _UI_MENU_KW=1
    for i in "${_UI_MENU_KEYS[@]}"; do
        (( ${#i} > _UI_MENU_KW )) && _UI_MENU_KW=${#i}
    done

    if ! _ui_interactive; then
        for ((i = 0; i < n; i++)); do
            [[ "${_UI_MENU_STYLES[$i]}" == "gap" ]] && { echo ""; continue; }
            echo -e " $(_ui_menu_style "${_UI_MENU_STYLES[$i]}")$(printf '%*s' "$_UI_MENU_KW" "${_UI_MENU_KEYS[$i]}"). ${_UI_MENU_LABELS[$i]}${RESET}"
        done
        read -rp "Выберите пункт: " key || key=""
        printf -v "$__var" '%s' "$key"
        return 0
    fi

    if [[ -n "$init" ]] && i=$(_ui_menu_index_of "$init"); then
        sel=$i
    elif [[ "${_UI_MENU_STYLES[0]:-}" == "gap" ]]; then
        sel=$(_ui_menu_next 0 1)
    fi

    local rows max first last drawn=0
    rows=$(tput lines 2>/dev/null || echo 24)
    max=$(( rows - 10 ))
    (( max < 5 )) && max=5
    first=0; last=$(( n - 1 ))
    _UI_MENU_WINDOWED=0
    (( n > max )) && _UI_MENU_WINDOWED=1

    printf '\e[?25l'
    stty -echo 2>/dev/null || true
    while true; do
        if (( n > max && sel >= 0 )); then
            (( sel < first )) && first=$sel
            (( sel > first + max - 1 )) && first=$(( sel - max + 1 ))
            last=$(( first + max - 1 ))
            (( last > n - 1 )) && last=$(( n - 1 ))
        fi
        (( drawn > 0 )) && printf '\e[%dA' "$drawn"
        _ui_menu_draw "$sel" "$first" "$last"
        drawn=$_UI_MENU_DRAWN

        IFS= read -rsn1 key || key=""
        case "$key" in
            $'\e')
                rest=""
                IFS= read -rsn2 -t 0.05 rest || true
                case "$rest" in
                    '[A'|'OA') (( sel < 0 )) && sel=$(_ui_menu_next "$n" -1) || sel=$(_ui_menu_next "$sel" -1) ;;
                    '[B'|'OB') (( sel < 0 )) && sel=$(_ui_menu_next -1 1) || sel=$(_ui_menu_next "$sel" 1) ;;
                    '[H'|'OH') sel=$(_ui_menu_next -1 1) ;;
                    '[F'|'OF') sel=$(_ui_menu_next "$n" -1) ;;
                    '') if i=$(_ui_menu_index_of "0"); then sel=$i; break; fi ;;
                    *) IFS= read -rsn5 -t 0.02 rest || true ;;
                esac
                _UI_MENU_TYPED=""; _UI_MENU_WARN="" ;;
            k) (( sel < 0 )) && sel=$(_ui_menu_next "$n" -1) || sel=$(_ui_menu_next "$sel" -1); _UI_MENU_TYPED=""; _UI_MENU_WARN="" ;;
            j) (( sel < 0 )) && sel=$(_ui_menu_next -1 1) || sel=$(_ui_menu_next "$sel" 1); _UI_MENU_TYPED=""; _UI_MENU_WARN="" ;;
            '') (( sel >= 0 )) && break ;;
            $'\x7f'|$'\b')
                _UI_MENU_TYPED="${_UI_MENU_TYPED%?}"; _UI_MENU_WARN=""
                if [[ -n "$_UI_MENU_TYPED" ]] && i=$(_ui_menu_index_of "$_UI_MENU_TYPED"); then sel=$i; fi ;;
            *)
                _UI_MENU_WARN=""
                local cand="${_UI_MENU_TYPED}${key}"
                if i=$(_ui_menu_index_of "$cand"); then
                    _UI_MENU_TYPED="$cand"; sel=$i
                elif _ui_menu_has_prefix "$cand"; then
                    _UI_MENU_TYPED="$cand"
                else
                    _UI_MENU_WARN="$cand"; _UI_MENU_TYPED=""; sel=-1
                fi ;;
        esac
    done
    printf '\e[%dA' "$drawn"
    _ui_menu_draw "$sel" "$first" "$last" 1
    printf '\e[J'
    stty echo 2>/dev/null || true
    printf '\e[?25h'
    printf -v "$__var" '%s' "${_UI_MENU_KEYS[$sel]}"
}

ui_input() {
    local __var="$1" label="$2" hint="${3:-}" note="${4:-}" first="" value=""
    ui_spin_stop
    label="${label%: }"; label="${label%:}"
    if ! _ui_interactive; then
        read -rp "${label}: " value || value=""
        printf -v "$__var" '%s' "$value"
        return 0
    fi
    echo -e "   ${BOLD}${label}${RESET}"
    [[ -n "$note" ]] && echo -e "   ${LIGHT_GRAY}${note}${RESET}"
    local p=$'\001'"${GREEN}"$'\002''›'$'\001'"${RESET}"$'\002'' '
    printf '   %s›%s %s%s%s\r' "$GREEN" "$RESET" "$LIGHT_GRAY" "$hint" "$RESET"
    printf '   %s›%s ' "$GREEN" "$RESET"
    stty -echo 2>/dev/null || true
    while true; do
        IFS= read -rsn1 first || first=""
        if [[ "$first" == $'\e' ]]; then
            IFS= read -rsn5 -t 0.02 first || true
            continue
        fi
        break
    done
    if [[ -z "$first" ]]; then
        stty echo 2>/dev/null || true
        printf '\e[K\n'
        printf -v "$__var" '%s' ""
        return 0
    fi
    printf '\r\e[K'
    stty echo 2>/dev/null || true
    IFS= read -re -i "$first" -p "   $p" value || value=""
    printf -v "$__var" '%s' "$value"
}

ui_confirm() {
    # Локальные переменные с префиксом __, чтобы не затенять имя переменной вызывающего кода
    local __var="$1" __q="${2:-}" __ans
    ui_spin_stop
    while true; do
        if ! read -rp "$(echo -e "${GREEN}[?]${RESET} ${__q:+$__q }(${GREEN}${BOLD}Y${RESET}/${RED}${BOLD}N${RESET}): ")" __ans; then
            echo ""
            printf -v "$__var" '%s' "n"
            return 0
        fi
        case "${__ans,,}" in
            y) printf -v "$__var" '%s' "y"; return 0 ;;
            n) printf -v "$__var" '%s' "n"; return 0 ;;
        esac
        if [[ -n "$(LC_ALL=C tr -d '\000-\177' <<< "$__ans")" ]]; then
            echo -e "    ${YELLOW}Переключите раскладку на английскую (Y/N)${RESET}"
        else
            echo -e "    ${YELLOW}Введите Y или N${RESET}"
        fi
    done
}

_ui_strip() {
    sed $'s/\x1b\\[[0-9;]*m//g' <<< "$1"
}

_ui_status_card() {
    local LC_ALL=C.UTF-8
    local title="$1"; shift
    local title_plain lw=0 vw=0 i j label plain inner cols hr="" pad
    title_plain=$(_ui_strip "$title")
    for ((i = 1; i <= $#; i += 2)); do
        j=$((i + 1))
        label="${!i}"
        plain=$(_ui_strip "${!j}")
        (( ${#label} > lw )) && lw=${#label}
        (( ${#plain} > vw )) && vw=${#plain}
    done
    inner=$(( lw + 3 + vw ))
    (( ${#title_plain} > inner )) && inner=${#title_plain}
    cols=$(tput cols 2>/dev/null || echo 80)

    if (( inner + 6 > cols )); then
        echo -e "  ${title}${RESET}"
        echo ""
        for ((i = 1; i <= $#; i += 2)); do
            j=$((i + 1)); label="${!i}"
            echo -e "  ${LIGHT_GRAY}${label}${RESET}$(printf '%*s' $((lw - ${#label} + 3)) '')${!j}${RESET}"
        done
        return 0
    fi

    for ((i = 0; i < inner + 4; i++)); do hr+="─"; done
    echo -e "${GREEN}╭${hr}╮${RESET}"
    echo -e "${GREEN}│${RESET}  ${title}${RESET}$(printf '%*s' $((inner - ${#title_plain} + 2)) '')${GREEN}│${RESET}"
    echo -e "${GREEN}├${hr}┤${RESET}"
    for ((i = 1; i <= $#; i += 2)); do
        j=$((i + 1)); label="${!i}"
        plain=$(_ui_strip "${!j}")
        pad=$(( inner - lw - 3 - ${#plain} + 2 ))
        echo -e "${GREEN}│${RESET}  ${LIGHT_GRAY}${label}${RESET}$(printf '%*s' $((lw - ${#label} + 3)) '')${!j}${RESET}$(printf '%*s' "$pad" '')${GREEN}│${RESET}"
    done
    echo -e "${GREEN}╰${hr}╯${RESET}"
}

# ============== ВАЛИДАЦИЯ ВВОДА ==============
# Значения попадают в config.env, который подключается через source,
# поэтому допускаем только безопасные символы.
_norm_repo() {
    local r="$1"
    r="${r#https://github.com/}"; r="${r#http://github.com/}"; r="${r#github.com/}"
    r="${r%.git}"; r="${r%/}"
    printf '%s' "$r"
}

_valid_repo()  { [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }
_valid_path()  { [[ "$1" =~ ^/[A-Za-z0-9._/-]+$ && "$1" != "/" ]]; }
_valid_asset() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
_valid_tag()   { [[ "$1" =~ ^[A-Za-z0-9._+-]+$ ]]; }

# ============== КОНФИГ И САМОУСТАНОВКА ==============
save_config() {
    mkdir -p "$INSTALL_DIR" "$LOG_DIR"
    cat > "$CONFIG_FILE" <<EOF
XRAY_REPO="${XRAY_REPO}"
XRAY_DIR="${XRAY_DIR}"
DOCKER_DIR="${DOCKER_DIR}"
ASSET_NAME="${ASSET_NAME}"
XRAY_VERSION="${XRAY_VERSION}"
EOF
    chmod 600 "$CONFIG_FILE"
}

setup_symlink() {
    [[ "$EUID" -ne 0 ]] && return 0
    if [[ -L "$SYMLINK_PATH" && "$(readlink -f "$SYMLINK_PATH")" == "$SCRIPT_PATH" ]]; then
        return 0
    fi
    ln -sf "$SCRIPT_PATH" "$SYMLINK_PATH"
}

first_run_wizard() {
    clear
    echo -e "${GREEN}${BOLD}Первичная настройка Xray Updater v${VERSION}${RESET}"
    echo ""

    local v
    ui_input v "GitHub-репозиторий с ядром (owner/repo)" "$XRAY_REPO" "Enter — оставить ${XRAY_REPO}"
    if [[ -n "$v" ]]; then
        v=$(_norm_repo "$v")
        if _valid_repo "$v"; then XRAY_REPO="$v"; else print_message "WARN" "Неверный формат, оставлен ${XRAY_REPO}"; fi
    fi
    echo ""

    ui_input v "Директория установки ядра" "$XRAY_DIR" "Enter — оставить ${XRAY_DIR}"
    v="${v%/}"
    if [[ -n "$v" ]]; then
        if _valid_path "$v"; then XRAY_DIR="$v"; else print_message "WARN" "Неверный путь, оставлен ${XRAY_DIR}"; fi
    fi
    echo ""

    ui_input v "Директория с docker-compose (Remnanode)" "$DOCKER_DIR" "Enter — оставить ${DOCKER_DIR}"
    v="${v%/}"
    if [[ -n "$v" ]]; then
        if _valid_path "$v"; then DOCKER_DIR="$v"; else print_message "WARN" "Неверный путь, оставлен ${DOCKER_DIR}"; fi
    fi
    echo ""

    ui_input v "Версия ядра" "latest" "Enter — последний релиз; либо тег, например v25.1.1"
    if [[ -n "$v" && "${v,,}" != "latest" ]]; then
        if _valid_tag "$v"; then XRAY_VERSION="$v"; else print_message "WARN" "Неверный тег, будет использован latest"; fi
    fi
    echo ""

    save_config
    print_message "SUCCESS" "Настройка завершена! Запускайте меню командой: ${BOLD}update-xray${RESET}"
    echo ""

    if [[ -z "$CLI_CMD" ]]; then
        local ans
        ui_confirm ans "Установить ядро сейчас?"
        if [[ "$ans" == "y" ]]; then
            install_core
            echo ""
        fi
        read -rp "Нажмите Enter для перехода в меню..."
    fi
}

load_or_init() {
    if [[ ! -f "$CONFIG_FILE" && "$SCRIPT_RUN_PATH" != "$SCRIPT_PATH" ]]; then
        mkdir -p "$INSTALL_DIR" "$LOG_DIR"
        cp "$SCRIPT_RUN_PATH" "$SCRIPT_PATH"
        chmod +x "$SCRIPT_PATH"
        setup_symlink
        exec "$SCRIPT_PATH" "$@"
    fi

    mkdir -p "$INSTALL_DIR" "$LOG_DIR"
    setup_symlink

    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
        XRAY_REPO="${XRAY_REPO:-Jolymmiles/Xray-core}"
        XRAY_DIR="${XRAY_DIR:-/opt/remnanode/custom-xray}"
        DOCKER_DIR="${DOCKER_DIR:-/opt/remnanode}"
        ASSET_NAME="${ASSET_NAME:-Xray-linux-64}"
        XRAY_VERSION="${XRAY_VERSION:-latest}"
    else
        first_run_wizard
    fi
}

# ============== GITHUB API ==============
RELEASE_TAG=""
DOWNLOAD_URL=""

# Анонимный лимит GitHub API — 60 запросов/час с одного IP.
# При ошибках 403/429 задайте токен: export GITHUB_TOKEN=ghp_xxx (или GITHUB_TOKEN=... update-xray install)
_gh_api() {
    local auth=()
    [[ -n "${GITHUB_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    curl -fsSL --connect-timeout 10 --max-time 30 \
        -H "Accept: application/vnd.github+json" "${auth[@]}" "https://api.github.com/$1" 2>/dev/null
}

# Определяет тег и ссылку на файл релиза.
# Коды возврата: 0 — ок; 1 — релиз не получен; 2 — релиз есть, но нет файла $ASSET_NAME
resolve_release() {
    local tag="${1:-$XRAY_VERSION}" path json
    RELEASE_TAG=""; DOWNLOAD_URL=""
    if [[ -z "$tag" || "$tag" == "latest" ]]; then
        path="repos/${XRAY_REPO}/releases/latest"
    else
        path="repos/${XRAY_REPO}/releases/tags/${tag}"
    fi
    json=$(_gh_api "$path") || return 1
    RELEASE_TAG=$(grep -m1 '"tag_name"' <<< "$json" | cut -d '"' -f 4)
    [[ -n "$RELEASE_TAG" ]] || return 1
    DOWNLOAD_URL=$(grep "browser_download_url" <<< "$json" | grep -F "$ASSET_NAME" | grep -v -e '\.zip' -e '\.dgst' | head -n1 | cut -d '"' -f 4)
    [[ -n "$DOWNLOAD_URL" ]] || return 2
    return 0
}

list_release_tags() {
    _gh_api "repos/${XRAY_REPO}/releases?per_page=20" 2>/dev/null | grep '"tag_name"' | cut -d '"' -f 4
}

# ============== DOCKER ==============
DC=()

_dc_cmd() {
    if docker compose version &> /dev/null; then
        DC=(docker compose)
    elif command -v docker-compose &> /dev/null; then
        DC=(docker-compose)
    else
        DC=()
        return 1
    fi
}

_docker_ready() {
    if [[ ! -d "$DOCKER_DIR" ]]; then
        print_message "WARN" "Директория ${DOCKER_DIR} не найдена."
        return 1
    fi
    if ! _dc_cmd; then
        print_message "WARN" "Команда docker compose не найдена."
        return 1
    fi
}

dc_run() {
    ( cd "$DOCKER_DIR" && "${DC[@]}" "$@" )
}

stop_stack() {
    if _docker_ready; then
        ui_spin_stop
        print_message "INFO" "Останавливаем docker compose..."
        dc_run stop
    else
        print_message "WARN" "Пропуск остановки контейнеров."
    fi
}

start_stack() {
    if _docker_ready; then
        ui_spin_stop
        print_message "INFO" "Запуск контейнера в директории ${DOCKER_DIR}..."
        dc_run up -d
    else
        print_message "ERROR" "Запуск невозможен."
        return 1
    fi
}

follow_logs() {
    _docker_ready || return 1
    ui_spin_stop
    print_message "INFO" "Подключение к логам (для выхода нажмите Ctrl+C)..."
    trap ':' INT
    ( cd "$DOCKER_DIR" && "${DC[@]}" logs -f --tail 100 )
    trap - INT
    echo ""
}

_compose_file() {
    local f
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
        [[ -f "${DOCKER_DIR}/${f}" ]] && { echo "${DOCKER_DIR}/${f}"; return 0; }
    done
    return 1
}

# Добавляет (или исправляет путь) проброса бинарника xray в docker-compose
ensure_compose_volume() {
    local cf mapping="${XRAY_DIR}/xray:${CONTAINER_XRAY_PATH}"
    if ! cf=$(_compose_file); then
        print_message "WARN" "Файл docker-compose не найден по пути ${DOCKER_DIR}. Пропуск обновления."
        return 0
    fi

    # Защита от дублирования: проверяем, нет ли уже этой строки в файле
    if _compose_has_our_volume; then
        print_message "INFO" "Проброс файла xray в volumes уже существует."
        return 0
    fi

    print_message "INFO" "Обновление файла ${cf}..."
    cp -f "$cf" "${cf}.bak"

    # Проброс на другой путь (например, после смены директории) — заменяем путь
    if grep -qE "^[[:space:]]*-[[:space:]]*[^[:space:]]+:${CONTAINER_XRAY_PATH}(:[a-z]+)?[[:space:]]*\$" "$cf"; then
        sed -i -E "s#^([[:space:]]*-[[:space:]]*)[^[:space:]]+:${CONTAINER_XRAY_PATH}((:[a-z]+)?[[:space:]]*)\$#\1${mapping}\2#" "$cf"
        print_message "SUCCESS" "Путь к xray в volumes обновлён."
        return 0
    fi

    # Если раздел volumes: уже существует, дописываем только строку
    if grep -q "^[[:space:]]*volumes:" "$cf"; then
        echo "      - ${mapping}" >> "$cf"
    else
        # Если раздела volumes: нет, создаем его с правильными отступами
        echo "    volumes:" >> "$cf"
        echo "      - ${mapping}" >> "$cf"
    fi
    print_message "SUCCESS" "Раздел volumes успешно добавлен."
}

# ============== ВКЛЮЧЕНИЕ / ОТКЛЮЧЕНИЕ / УДАЛЕНИЕ ЯДРА ==============
# Регулярка строки проброса xray в volumes (любой путь на хосте)
_volume_re() {
    printf '%s' "^[[:space:]]*-[[:space:]]*[\"']?[^[:space:]\"']+:${CONTAINER_XRAY_PATH}(:[a-z]+)?[\"']?[[:space:]]*\$"
}

# Есть ли в compose проброс xray на любой путь
_compose_has_volume() {
    local cf
    cf=$(_compose_file) || return 1
    grep -qE "$(_volume_re)" "$cf"
}

# Есть ли в compose проброс именно нашего бинарника (${XRAY_DIR}/xray)
_compose_has_our_volume() {
    local cf
    cf=$(_compose_file) || return 1
    grep -qE "^[[:space:]]*-[[:space:]]*[\"']?${XRAY_DIR}/xray:${CONTAINER_XRAY_PATH}(:[a-z]+)?[\"']?[[:space:]]*\$" "$cf"
}

# Состояние кастомного ядра:
#   enabled  — бинарник есть и проброшен в контейнер
#   disabled — бинарник есть, проброса нет (контейнер использует штатное ядро)
#   foreign  — проброс xray ведёт на другой путь
#   broken   — проброс есть, а файла ядра нет
#   absent   — ядро не установлено
core_state() {
    local has_bin=false
    [[ -f "${XRAY_DIR}/xray" ]] && has_bin=true
    if _compose_has_our_volume; then
        [[ "$has_bin" == true ]] && echo enabled || echo broken
    elif _compose_has_volume; then
        echo foreign
    else
        [[ "$has_bin" == true ]] && echo disabled || echo absent
    fi
}

# Убирает проброс xray из docker-compose (пустую секцию volumes, оставшуюся после этого, тоже)
remove_compose_volume() {
    local cf tmp
    if ! cf=$(_compose_file); then
        print_message "WARN" "Файл docker-compose не найден по пути ${DOCKER_DIR}."
        return 1
    fi
    if ! _compose_has_volume; then
        print_message "INFO" "Проброс xray в ${cf} отсутствует."
        return 0
    fi

    print_message "INFO" "Обновление файла ${cf}..."
    cp -f "$cf" "${cf}.bak"
    tmp=$(mktemp)
    awk -v re="$(_volume_re)" '
        BEGIN { hold = ""; removed = 0 }
        {
            line = $0
            if (hold != "") {
                if (line ~ re) { removed = 1; next }
                if (removed && line !~ /^[[:space:]]*-/) { hold = ""; removed = 0 }
                else { print hold; hold = ""; removed = 0 }
            }
            if (line ~ /^[[:space:]]*volumes:[[:space:]]*$/) { hold = line; next }
            if (line ~ re) next
            print line
        }
        END { if (hold != "" && !removed) print hold }
    ' "$cf" > "$tmp" && cat "$tmp" > "$cf"
    rm -f "$tmp"

    if _compose_has_volume; then
        print_message "ERROR" "Не удалось убрать проброс xray из ${cf}. Резервная копия: ${cf}.bak"
        return 1
    fi
    print_message "SUCCESS" "Проброс xray убран из volumes."
}

# Остановка контейнера и запуск по новой с выводом логов
restart_with_logs() {
    echo "========================================"
    stop_stack
    start_stack || return 1
    if [[ "$NO_LOGS" != true ]] && _ui_interactive; then
        follow_logs
    fi
    return 0
}

disable_core() {
    LOG_CATEGORY="update"
    if [[ "$EUID" -ne 0 ]]; then
        print_message "ERROR" "Для этой операции требуются права root."
        return 1
    fi
    if ! _compose_file > /dev/null; then
        print_message "ERROR" "Файл docker-compose не найден в ${DOCKER_DIR}."
        return 1
    fi
    if ! _compose_has_volume; then
        print_message "INFO" "Кастомное ядро уже отключено."
        return 0
    fi
    remove_compose_volume || return 1
    print_message "SUCCESS" "Кастомное ядро отключено. Файл ${XRAY_DIR}/xray сохранён."
    restart_with_logs
}

enable_core() {
    LOG_CATEGORY="update"
    if [[ "$EUID" -ne 0 ]]; then
        print_message "ERROR" "Для этой операции требуются права root."
        return 1
    fi
    if [[ ! -f "${XRAY_DIR}/xray" ]]; then
        print_message "ERROR" "Ядро не найдено в ${XRAY_DIR}. Сначала установите его (install)."
        return 1
    fi
    if ! _compose_file > /dev/null; then
        print_message "ERROR" "Файл docker-compose не найден в ${DOCKER_DIR}."
        return 1
    fi
    if _compose_has_our_volume; then
        print_message "INFO" "Кастомное ядро уже включено."
        return 0
    fi
    ensure_compose_volume
    _compose_has_our_volume || { print_message "ERROR" "Не удалось добавить проброс xray в docker-compose."; return 1; }
    print_message "SUCCESS" "Кастомное ядро включено."
    restart_with_logs
}

# Включено/проброс есть -> отключить; иначе -> включить
toggle_core() {
    case "$(core_state)" in
        enabled|foreign|broken) disable_core ;;
        *) enable_core ;;
    esac
}

# Защита от удаления системных путей, docker-compose и самого скрипта
_safe_remove_dir() {
    local d="${XRAY_DIR%/}"
    _valid_path "$d" || return 1
    (( $(tr -cd '/' <<< "$d" | wc -c) >= 2 )) || return 1
    case "$d" in
        /usr/local|/usr/bin|/usr/sbin|/usr/lib|/usr/share|/var/lib|/var/log|/var/tmp|/var/www) return 1 ;;
    esac
    [[ "${DOCKER_DIR%/}/" == "${d}/"* ]] && return 1
    [[ "${INSTALL_DIR%/}/" == "${d}/"* ]] && return 1
    return 0
}

remove_core() {
    LOG_CATEGORY="update"
    local ans extra
    if [[ "$EUID" -ne 0 ]]; then
        print_message "ERROR" "Для этой операции требуются права root."
        return 1
    fi
    if ! _safe_remove_dir; then
        print_message "ERROR" "Удаление ${XRAY_DIR} запрещено: путь системный либо содержит docker-compose или папку скрипта."
        return 1
    fi
    if [[ ! -e "$XRAY_DIR" ]] && ! _compose_has_volume; then
        print_message "INFO" "Кастомное ядро не установлено — удалять нечего."
        return 0
    fi

    print_message "WARN" "Будет убран проброс xray из docker-compose, удалена папка ${BOLD}${XRAY_DIR}${RESET} и перезапущен контейнер."
    print_message "INFO" "Сам скрипт и его настройки не затрагиваются."
    if [[ -d "$XRAY_DIR" ]]; then
        extra=$(find "$XRAY_DIR" -mindepth 1 -not -name xray 2>/dev/null | wc -l)
        (( extra > 0 )) && print_message "WARN" "В папке есть другие файлы (${extra} шт.) — они тоже будут удалены."
    fi
    if [[ "$ASSUME_YES" != true ]]; then
        ui_confirm ans "Удалить кастомное ядро полностью?"
        if [[ "$ans" != "y" ]]; then
            print_message "INFO" "Удаление отменено."
            return 0
        fi
    fi

    # Сначала убираем проброс, иначе docker создаст на месте файла пустую директорию
    if _compose_file > /dev/null; then
        remove_compose_volume || return 1
    else
        print_message "WARN" "Файл docker-compose не найден в ${DOCKER_DIR} — пропуск правки."
    fi

    if [[ -e "$XRAY_DIR" ]]; then
        if ! rm -rf "$XRAY_DIR"; then
            print_message "ERROR" "Не удалось удалить ${XRAY_DIR}."
            return 1
        fi
    fi
    rm -f "$INSTALLED_FILE"
    print_message "SUCCESS" "Кастомное ядро полностью удалено."
    restart_with_logs
}

# ============== УСТАНОВКА / ОБНОВЛЕНИЕ ЯДРА ==============
_installed_field() {
    local f1="" f2="" f3=""
    [[ -f "$INSTALLED_FILE" ]] || return 0
    IFS='|' read -r f1 f2 f3 < "$INSTALLED_FILE"
    case "$1" in
        1) printf '%s' "$f1" ;;
        2) printf '%s' "$f2" ;;
        3) printf '%s' "$f3" ;;
    esac
}

_binary_version_short() {
    [[ -x "${XRAY_DIR}/xray" ]] || return 1
    "${XRAY_DIR}/xray" version 2>/dev/null | head -n1 | awk '{print $1, $2}'
}

install_core() {
    LOG_CATEGORY="update"
    local target="${XRAY_DIR}/xray" is_new=false tmp ver_line rc pre_state
    pre_state=$(core_state)

    if [[ "$EUID" -ne 0 ]]; then
        print_message "ERROR" "Для установки требуются права root."
        return 1
    fi

    # Если файл уже существует — потребуется остановить docker compose
    if [[ -f "$target" ]]; then
        print_message "INFO" "Файл ${target} найден. Выполняется обновление."
    else
        print_message "INFO" "Файл ${target} не найден. Начинаем чистую установку."
        is_new=true
    fi

    # Получаем URL нужной версии через API GitHub
    local want="$XRAY_VERSION"
    ui_spin_start "Поиск ${ASSET_NAME} (${want}) в ${XRAY_REPO}..."
    resolve_release "$want"; rc=$?
    if (( rc == 1 )); then
        print_message "ERROR" "Не удалось получить релиз ${want} из ${XRAY_REPO}. Проверьте репозиторий, тег, доступ к api.github.com и лимит API (при 403/429 задайте GITHUB_TOKEN)."
        return 1
    elif (( rc == 2 )); then
        print_message "ERROR" "Не удалось найти ссылку на файл ${ASSET_NAME} в релизе ${RELEASE_TAG}."
        return 1
    fi
    print_message "SUCCESS" "Релиз: ${BOLD}${RELEASE_TAG}${RESET}"
    print_message "INFO" "Ссылка получена: ${DOWNLOAD_URL}"

    # Создаем целевую директорию, если её нет
    if ! mkdir -p "$XRAY_DIR"; then
        print_message "ERROR" "Не удалось создать директорию ${XRAY_DIR}."
        return 1
    fi

    # Временный файл рядом с целью — для безопасного (атомарного) перемещения
    tmp=$(mktemp "${XRAY_DIR}/.xray.XXXXXX") || { print_message "ERROR" "Не удалось создать временный файл в ${XRAY_DIR}."; return 1; }

    ui_spin_start "Скачивание ядра..."
    if ! curl -fsSL --connect-timeout 15 --max-time 600 -o "$tmp" "$DOWNLOAD_URL" || [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        print_message "ERROR" "Ошибка скачивания ядра. Текущая установка не изменена."
        return 1
    fi
    chmod 755 "$tmp"

    # Проверяем, что скачанный файл запускается, до замены рабочего бинарника
    ver_line=$("$tmp" version 2>/dev/null | head -n1)
    if [[ -z "$ver_line" ]]; then
        rm -f "$tmp"
        print_message "ERROR" "Скачанный файл не запускается (проверьте имя файла релиза и архитектуру). Текущая установка не изменена."
        return 1
    fi
    print_message "SUCCESS" "Ядро скачано."

    # Останавливаем контейнеры перед заменой файла (только при обновлении)
    [[ "$is_new" == false ]] && stop_stack

    # Перемещаем бинарный файл на его рабочее место
    print_message "INFO" "Установка файла xray в ${XRAY_DIR}..."
    mv -f "$tmp" "$target"
    chmod 755 "$target"
    echo "${RELEASE_TAG}|$(date '+%Y-%m-%d %H:%M')|${XRAY_REPO}" > "$INSTALLED_FILE"

    # Добавляем/проверяем volumes в docker-compose (отключённое ядро молча не включаем)
    if [[ "$pre_state" == "disabled" ]]; then
        print_message "INFO" "Кастомное ядро отключено — проброс в docker-compose не добавляется (включить: update-xray enable)."
    else
        ensure_compose_volume
    fi

    print_message "SUCCESS" "Установка ядра завершена!"
    print_message "INFO" "Установленная версия: ${BOLD}${ver_line}${RESET}"

    # Запуск Docker контейнеров и вывод логов
    echo "========================================"
    start_stack || return 0
    if [[ "$NO_LOGS" != true ]] && _ui_interactive; then
        follow_logs
    fi
    return 0
}

# Сохраняет выбранную версию (latest или тег), проверяя что релиз существует
set_version() {
    local v="$1" rc
    LOG_CATEGORY="update"
    if [[ "${v,,}" == "latest" ]]; then
        XRAY_VERSION="latest"; save_config
        print_message "SUCCESS" "Версия ядра: ${BOLD}всегда последний релиз${RESET}"
        return 0
    fi
    if ! _valid_tag "$v"; then
        print_message "ERROR" "Неверный формат тега: ${v}"
        return 1
    fi

    ui_spin_start "Проверяю релиз ${v} в ${XRAY_REPO}..."
    resolve_release "$v"; rc=$?
    if (( rc == 1 )) && [[ "$v" != v* ]]; then
        resolve_release "v${v}"; rc=$?
    fi
    if (( rc == 1 )); then
        print_message "ERROR" "Релиз ${v} не найден в ${XRAY_REPO}."
        return 1
    elif (( rc == 2 )); then
        print_message "ERROR" "В релизе ${RELEASE_TAG} нет файла ${ASSET_NAME}."
        return 1
    fi

    XRAY_VERSION="$RELEASE_TAG"; save_config
    print_message "SUCCESS" "Версия ядра зафиксирована: ${BOLD}${XRAY_VERSION}${RESET}"
}

check_updates() {
    LOG_CATEGORY="update"
    local rc inst_tag latest_tag ans
    ui_spin_start "Проверяю последний релиз ${XRAY_REPO}..."
    resolve_release latest; rc=$?
    if (( rc == 1 )); then
        print_message "ERROR" "Не удалось получить информацию о релизе из ${XRAY_REPO}."
        return 1
    fi
    latest_tag="$RELEASE_TAG"
    inst_tag=$(_installed_field 1)

    print_message "INFO" "Установлено:     ${BOLD}${inst_tag:-неизвестно}${RESET} ${LIGHT_GRAY}$(_binary_version_short)${RESET}"
    print_message "INFO" "Последний релиз: ${BOLD}${GREEN}${latest_tag}${RESET}"
    (( rc == 2 )) && print_message "WARN" "В последнем релизе нет файла ${ASSET_NAME}."
    echo ""

    if [[ "$inst_tag" == "$latest_tag" ]]; then
        print_message "SUCCESS" "У вас установлена актуальная версия."
        return 0
    fi
    (( rc == 2 )) && return 1
    _ui_interactive || return 0

    if [[ "$XRAY_VERSION" != "latest" ]]; then
        print_message "INFO" "Сейчас версия зафиксирована: ${XRAY_VERSION}"
        ui_confirm ans "Перейти на последний релиз ${latest_tag} и установить?"
        [[ "$ans" == "y" ]] || return 0
        XRAY_VERSION="latest"; save_config
    else
        ui_confirm ans "Установить ${latest_tag}?"
        [[ "$ans" == "y" ]] || return 0
    fi
    install_core
}

# ============== ОБНОВЛЕНИЕ СКРИПТА ==============
_version_lt() {
    [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]
}

update_script() {
    LOG_CATEGORY="system"
    clear
    echo -e "${GREEN}${BOLD}Обновление скрипта${RESET}"
    echo ""

    if [[ "$EUID" -ne 0 ]]; then
        print_message "ERROR" "Для обновления требуются права root."
        return 1
    fi
    if [[ -z "$SCRIPT_REPO_URL" ]]; then
        print_message "WARN" "Ссылка SCRIPT_REPO_URL не задана. Укажите raw-ссылку на скрипт в начале ${SCRIPT_PATH}."
        return 1
    fi

    ui_spin_start "Проверяю последнюю версию на GitHub..."
    local remote_ver
    remote_ver=$(curl -fsSL --max-time 15 "$SCRIPT_REPO_URL" 2>/dev/null | grep -m 1 '^VERSION=' | cut -d'"' -f2)

    if [[ -z "$remote_ver" ]]; then
        print_message "ERROR" "Не удалось получить информацию о версии с GitHub."
        return 1
    fi

    print_message "INFO" "Текущая версия:   ${BOLD}${VERSION}${RESET}"
    print_message "INFO" "Версия на GitHub: ${BOLD}${GREEN}${remote_ver}${RESET}"
    echo ""

    local confirm="n"
    if _version_lt "$VERSION" "$remote_ver"; then
        ui_confirm confirm "Доступно обновление до v${remote_ver}. Установить?"
    else
        print_message "SUCCESS" "У вас установлена актуальная версия."
        ui_confirm confirm "Принудительно переустановить с GitHub?"
    fi

    [[ "$confirm" != "y" ]] && { print_message "INFO" "Обновление отменено."; return 0; }

    local tmp_script="${SCRIPT_PATH}.tmp"
    ui_spin_start "Загружаю новую версию..."
    if ! curl -fsSL --max-time 30 "$SCRIPT_REPO_URL" -o "$tmp_script"; then
        rm -f "$tmp_script"
        print_message "ERROR" "Ошибка загрузки файла с GitHub."
        return 1
    fi

    if [[ ! -s "$tmp_script" ]] || ! head -n 1 "$tmp_script" | grep -qE '^#!.*bash'; then
        rm -f "$tmp_script"
        print_message "ERROR" "Загруженный файл повреждён или не является bash-скриптом."
        return 1
    fi

    cp -f "$SCRIPT_PATH" "${SCRIPT_PATH}.bak" 2>/dev/null || true
    mv -f "$tmp_script" "$SCRIPT_PATH"
    chmod +x "$SCRIPT_PATH"
    setup_symlink

    print_message "SUCCESS" "Скрипт обновлён до v${remote_ver}! Конфигурация сохранена."
    echo ""
    if _ui_interactive; then
        read -rp "Нажмите Enter для перезапуска..."
        exec "$SCRIPT_PATH"
    fi
}

# ============== КАРТОЧКА СТАТУСА ==============
show_status_card() {
    local title="${GREEN}${BOLD}Xray Updater${RESET}  ${LIGHT_GRAY}v${VERSION}${RESET}"
    local repo_val ver_val inst_val dir_val docker_val asset_val state_val
    local bin_ver inst_tag inst_date cf

    repo_val="${BOLD}${XRAY_REPO}${RESET}"
    asset_val="${BOLD}${ASSET_NAME}${RESET}"

    if [[ "$XRAY_VERSION" == "latest" ]]; then
        ver_val="${BOLD}Последний релиз${RESET} ${LIGHT_GRAY}(latest)${RESET}"
    else
        ver_val="${YELLOW}Зафиксирована${RESET} · ${BOLD}${XRAY_VERSION}${RESET}"
    fi

    if bin_ver=$(_binary_version_short) && [[ -n "$bin_ver" ]]; then
        inst_tag=$(_installed_field 1); inst_date=$(_installed_field 2)
        if [[ -n "$inst_tag" ]]; then
            inst_val="${GREEN}✓${RESET} ${BOLD}${bin_ver}${RESET} ${LIGHT_GRAY}(${inst_tag}, ${inst_date})${RESET}"
        else
            inst_val="${GREEN}✓${RESET} ${BOLD}${bin_ver}${RESET}"
        fi
    elif [[ -f "${XRAY_DIR}/xray" ]]; then
        inst_val="${YELLOW}⚠ Файл есть, но не запускается${RESET}"
    else
        inst_val="${RED}Не установлено${RESET}"
    fi

    case "$(core_state)" in
        enabled)  state_val="${GREEN}Включено${RESET}" ;;
        disabled) state_val="${YELLOW}Отключено${RESET} ${LIGHT_GRAY}(штатное ядро контейнера)${RESET}" ;;
        foreign)  state_val="${YELLOW}⚠ Проброс ведёт на другой путь${RESET}" ;;
        broken)   state_val="${RED}✗ Проброс есть, файла ядра нет${RESET}" ;;
        *)        state_val="${LIGHT_GRAY}Не установлено${RESET}" ;;
    esac

    dir_val="${BOLD}${XRAY_DIR}${RESET}"

    if cf=$(_compose_file); then
        docker_val="${BOLD}${DOCKER_DIR}${RESET} ${LIGHT_GRAY}($(basename "$cf"))${RESET}"
    else
        docker_val="${BOLD}${DOCKER_DIR}${RESET} ${RED}compose-файл не найден${RESET}"
    fi

    _ui_status_card "$title" \
        "Репозиторий" "$repo_val" \
        "Файл релиза" "$asset_val" \
        "Версия"      "$ver_val" \
        "Установлено" "$inst_val" \
        "Состояние"   "$state_val" \
        "Ядро в"      "$dir_val" \
        "Docker"      "$docker_val"
}

# ============== ПОДМЕНЮ НАСТРОЕК ==============
_offer_install() {
    local ans
    echo ""
    ui_confirm ans "Установить / обновить ядро сейчас?"
    [[ "$ans" == "y" ]] && install_core
}

menu_version() {
    local choice
    while true; do
        clear
        echo -e "${GREEN}${BOLD}Версия ядра${RESET}"
        echo ""
        if [[ "$XRAY_VERSION" == "latest" ]]; then
            print_message "INFO" "Режим:        ${BOLD}последний релиз (latest)${RESET}"
        else
            print_message "INFO" "Режим:        ${BOLD}зафиксирована ${XRAY_VERSION}${RESET}"
        fi
        print_message "INFO" "Установлено:  ${BOLD}$(_installed_field 1)${RESET} ${LIGHT_GRAY}$(_binary_version_short)${RESET}"
        echo ""

        ui_menu_reset
        ui_menu_add 1 "Всегда последний релиз (latest)"
        ui_menu_add 2 "Выбрать из списка релизов"
        ui_menu_add 3 "Ввести тег вручную"
        ui_menu_add 4 "Проверить наличие обновлений"
        ui_menu_gap
        ui_menu_add 0 "Назад"
        ui_menu_choose choice
        echo ""

        case "$choice" in
            1)
                set_version latest && _offer_install
                ;;
            2)
                ui_spin_start "Загружаю список релизов ${XRAY_REPO}..."
                local tags=() t i=1 inst pick mark
                mapfile -t tags < <(list_release_tags)
                ui_spin_stop
                if (( ${#tags[@]} == 0 )); then
                    print_message "ERROR" "Не удалось получить список релизов ${XRAY_REPO}."
                else
                    inst=$(_installed_field 1)
                    ui_menu_reset
                    for t in "${tags[@]}"; do
                        mark=""
                        [[ "$t" == "$XRAY_VERSION" ]] && mark+="  ← выбрана"
                        [[ "$t" == "$inst" ]] && mark+="  (установлена)"
                        ui_menu_add "$i" "${t}${mark}"
                        i=$((i + 1))
                    done
                    ui_menu_gap
                    ui_menu_add 0 "Назад"
                    print_message "ACTION" "Выберите релиз:"
                    ui_menu_choose pick
                    echo ""
                    if [[ "$pick" =~ ^[0-9]+$ && "$pick" != "0" ]]; then
                        set_version "${tags[$((pick - 1))]}" && _offer_install
                    else
                        continue
                    fi
                fi
                ;;
            3)
                local val
                ui_input val "Тег релиза" "v25.1.1" "Либо latest"
                if [[ -n "$val" ]]; then
                    set_version "$val" && _offer_install
                else
                    continue
                fi
                ;;
            4)
                check_updates
                ;;
            0) return ;;
        esac
        echo ""
        read -rp "Нажмите Enter..."
    done
}

change_repo() {
    local r old="$XRAY_REPO" rc ans
    r=$(_norm_repo "$1")
    if ! _valid_repo "$r"; then
        print_message "ERROR" "Неверный формат. Ожидается owner/repo, например Jolymmiles/Xray-core."
        return 1
    fi
    [[ "$r" == "$old" ]] && { print_message "INFO" "Репозиторий не изменился."; return 0; }

    XRAY_REPO="$r"
    ui_spin_start "Проверяю репозиторий ${r}..."
    resolve_release latest; rc=$?
    if (( rc == 1 )); then
        XRAY_REPO="$old"
        print_message "ERROR" "Не удалось получить последний релиз ${r}. Проверьте имя репозитория и наличие релизов."
        return 1
    elif (( rc == 2 )); then
        print_message "WARN" "В релизе ${RELEASE_TAG} нет файла ${ASSET_NAME}. Возможно, нужно изменить имя файла релиза."
        ui_confirm ans "Всё равно использовать репозиторий ${r}?"
        if [[ "$ans" != "y" ]]; then XRAY_REPO="$old"; return 1; fi
    fi

    XRAY_VERSION="latest"
    save_config
    print_message "SUCCESS" "Репозиторий: ${BOLD}${XRAY_REPO}${RESET}. Версия сброшена на latest (${RELEASE_TAG})."
}

menu_repo() {
    local choice
    while true; do
        clear
        echo -e "${GREEN}${BOLD}Репозиторий с ядром${RESET}"
        echo ""
        print_message "INFO" "Репозиторий:  ${BOLD}${XRAY_REPO}${RESET}"
        print_message "INFO" "Файл релиза:  ${BOLD}${ASSET_NAME}${RESET}"
        echo ""

        ui_menu_reset
        ui_menu_add 1 "Изменить репозиторий (owner/repo)"
        ui_menu_add 2 "Изменить имя файла релиза"
        ui_menu_add 3 "Проверить репозиторий (последний релиз)"
        ui_menu_gap
        ui_menu_add 0 "Назад"
        ui_menu_choose choice
        echo ""

        case "$choice" in
            1)
                local val
                ui_input val "GitHub-репозиторий" "$XRAY_REPO" "Формат owner/repo или ссылка https://github.com/owner/repo"
                [[ -n "$val" ]] && change_repo "$val"
                ;;
            2)
                local val
                ui_input val "Имя файла релиза" "$ASSET_NAME" "Точное имя ассета без .zip, например Xray-linux-64"
                if [[ -n "$val" ]]; then
                    if _valid_asset "$val"; then
                        ASSET_NAME="$val"; save_config
                        print_message "SUCCESS" "Файл релиза: ${BOLD}${ASSET_NAME}${RESET}"
                    else
                        print_message "ERROR" "Недопустимые символы в имени файла."
                    fi
                fi
                ;;
            3)
                ui_spin_start "Проверяю ${XRAY_REPO}..."
                resolve_release latest; rc=$?
                if (( rc == 0 )); then
                    print_message "SUCCESS" "Последний релиз: ${BOLD}${RELEASE_TAG}${RESET}"
                    print_message "INFO" "Файл: ${DOWNLOAD_URL}"
                elif (( rc == 2 )); then
                    print_message "WARN" "Релиз ${RELEASE_TAG} найден, но файла ${ASSET_NAME} в нём нет."
                else
                    print_message "ERROR" "Не удалось получить релиз ${XRAY_REPO}."
                fi
                ;;
            0) return ;;
        esac
        echo ""
        read -rp "Нажмите Enter..."
    done
}

change_xray_dir() {
    local new="${1%/}" old="$XRAY_DIR" ans moved=false
    if ! _valid_path "$new"; then
        print_message "ERROR" "Нужен абсолютный путь без пробелов и спецсимволов."
        return 1
    fi
    [[ "$new" == "$old" ]] && { print_message "INFO" "Директория не изменилась."; return 0; }

    if [[ -f "${old}/xray" ]]; then
        ui_confirm ans "Переместить текущий бинарник из ${old} в ${new}?"
        if [[ "$ans" == "y" ]]; then
            if mkdir -p "$new" && mv -f "${old}/xray" "${new}/xray"; then
                moved=true
            else
                print_message "ERROR" "Не удалось переместить файл. Директория не изменена."
                return 1
            fi
        fi
    fi

    XRAY_DIR="$new"
    save_config
    print_message "SUCCESS" "Директория ядра: ${BOLD}${XRAY_DIR}${RESET}"

    if [[ "$moved" == true ]]; then
        ensure_compose_volume
        ui_confirm ans "Пересоздать контейнеры сейчас (docker compose up -d)?"
        [[ "$ans" == "y" ]] && start_stack
    else
        print_message "INFO" "Ядро появится в новой директории после установки (пункт 1 главного меню), docker-compose будет обновлён автоматически."
    fi
}

menu_paths() {
    local choice
    while true; do
        clear
        echo -e "${GREEN}${BOLD}Директории${RESET}"
        echo ""
        print_message "INFO" "Ядро:            ${BOLD}${XRAY_DIR}${RESET}"
        print_message "INFO" "Docker-compose:  ${BOLD}${DOCKER_DIR}${RESET}"
        echo ""

        ui_menu_reset
        ui_menu_add 1 "Изменить директорию установки ядра"
        ui_menu_add 2 "Изменить директорию docker-compose"
        ui_menu_gap
        ui_menu_add 0 "Назад"
        ui_menu_choose choice
        echo ""

        case "$choice" in
            1)
                local val
                ui_input val "Директория установки ядра" "$XRAY_DIR" "Абсолютный путь, например /opt/remnanode/custom-xray"
                [[ -n "$val" ]] && change_xray_dir "$val"
                ;;
            2)
                local val
                ui_input val "Директория с docker-compose" "$DOCKER_DIR" "Абсолютный путь, например /opt/remnanode"
                val="${val%/}"
                if [[ -n "$val" ]]; then
                    if _valid_path "$val"; then
                        DOCKER_DIR="$val"; save_config
                        print_message "SUCCESS" "Директория docker-compose: ${BOLD}${DOCKER_DIR}${RESET}"
                        [[ -d "$DOCKER_DIR" ]] || print_message "WARN" "Директория пока не существует."
                    else
                        print_message "ERROR" "Нужен абсолютный путь без пробелов и спецсимволов."
                    fi
                fi
                ;;
            0) return ;;
        esac
        echo ""
        read -rp "Нажмите Enter..."
    done
}

menu_logs() {
    local choice
    while true; do
        clear
        echo -e "${GREEN}${BOLD}Просмотр логов${RESET}"
        echo ""
        ui_menu_reset
        ui_menu_add 1 "Лог обновлений (update.log)"
        ui_menu_add 2 "Лог ошибок (error.log)"
        ui_menu_add 3 "Логи контейнеров (docker compose logs -f)"
        ui_menu_gap
        ui_menu_add 0 "Назад"
        ui_menu_choose choice
        echo ""

        clear
        case "$choice" in
            1)
                echo -e "${GREEN}${BOLD}${LOG_DIR}/update.log${RESET}\n"
                if [[ -s "${LOG_DIR}/update.log" ]]; then tail -n 50 "${LOG_DIR}/update.log"; else print_message "INFO" "Лог пока пуст."; fi
                ;;
            2)
                echo -e "${GREEN}${BOLD}${LOG_DIR}/error.log${RESET}\n"
                if [[ -s "${LOG_DIR}/error.log" ]]; then tail -n 50 "${LOG_DIR}/error.log"; else print_message "INFO" "Ошибок не зафиксировано."; fi
                ;;
            3)
                follow_logs
                ;;
            0) return ;;
        esac
        echo ""
        read -rp "Нажмите Enter..."
    done
}

uninstall_all() {
    local ans
    print_message "WARN" "Будут удалены: симлинк ${SYMLINK_PATH} и папка ${INSTALL_DIR} (конфиг, логи)."
    print_message "INFO" "Установленное ядро (${XRAY_DIR}/xray) и docker-compose не затрагиваются."
    ui_confirm ans "Точно удалить?"
    [[ "$ans" != "y" ]] && return

    rm -f "$SYMLINK_PATH"
    rm -rf "$INSTALL_DIR"
    print_message "SUCCESS" "Скрипт удалён."
    exit 0
}

# ============== ГЛАВНОЕ МЕНЮ ==============
main_menu() {
    local choice=""
    while true; do
        LOG_CATEGORY="system"
        clear
        show_status_card
        echo ""

        ui_menu_reset
        ui_menu_add 1 "Установить / обновить ядро" primary
        ui_menu_add 2 "Версия ядра (latest / выбор версии)" primary
        case "$(core_state)" in
            enabled|foreign|broken) ui_menu_add 3 "Отключить кастомное ядро" warn ;;
            *)                      ui_menu_add 3 "Включить кастомное ядро" primary ;;
        esac
        ui_menu_gap
        ui_menu_add 4 "Репозиторий с ядром"
        ui_menu_add 5 "Директории (ядро / docker-compose)"
        ui_menu_add 6 "Логи"
        ui_menu_gap
        ui_menu_add 7 "Удалить кастомное ядро (volume + папка)" danger
        ui_menu_gap
        ui_menu_add 8 "Обновить скрипт" warn
        ui_menu_add 9 "Удалить сам скрипт" danger
        ui_menu_gap
        ui_menu_add 0 "Выход"
        ui_menu_footer "Команды: update-xray [install [тег]|version [тег]|enable|disable|remove|check|status|logs|update-script|uninstall]"
        ui_menu_choose choice "$choice"
        echo ""

        case "$choice" in
            1) install_core; echo ""; read -rp "Нажмите Enter..." ;;
            2) menu_version ;;
            3) toggle_core; echo ""; read -rp "Нажмите Enter..." ;;
            4) menu_repo ;;
            5) menu_paths ;;
            6) menu_logs ;;
            7) remove_core; echo ""; read -rp "Нажмите Enter..." ;;
            8) update_script; echo ""; read -rp "Нажмите Enter..." ;;
            9) uninstall_all ;;
            0) exit 0 ;;
        esac
    done
}

# ============== ТОЧКА ВХОДА ==============
# Проверка наличия необходимых утилит
for cmd in curl grep sed awk; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Ошибка: утилита $cmd не установлена. Установите ее и повторите попытку."
        exit 1
    fi
done

if [[ "$EUID" -ne 0 ]]; then
    echo "Ошибка: скрипт нужно запускать от root (sudo)."
    exit 1
fi

load_or_init "$@"

ARGS=()
for a in "$@"; do
    case "$a" in
        --no-logs) NO_LOGS=true ;;
        -y|--yes)  ASSUME_YES=true ;;
        *)         ARGS+=("$a") ;;
    esac
done
set -- "${ARGS[@]}"

case "${1:-}" in
    "")
        main_menu
        ;;
    install|update)
        LOG_CATEGORY="update"
        if [[ -n "${2:-}" ]]; then set_version "$2" || exit 1; fi
        install_core
        ;;
    version)
        if [[ -n "${2:-}" ]]; then
            set_version "$2"
        else
            echo "${XRAY_VERSION}"
        fi
        ;;
    enable)
        enable_core
        ;;
    disable)
        disable_core
        ;;
    remove)
        remove_core
        ;;
    check)
        check_updates
        ;;
    status)
        show_status_card
        ;;
    logs)
        follow_logs
        ;;
    update-script)
        update_script
        ;;
    uninstall)
        uninstall_all
        ;;
    *)
        echo "Использование: update-xray [install [тег|latest]|version [тег|latest]|enable|disable|remove|check|status|logs|update-script|uninstall] [--no-logs] [--yes]"
        exit 1
        ;;
esac
