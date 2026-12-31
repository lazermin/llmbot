#!/usr/bin/env bash
set -euo pipefail

source_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
target_dir="$source_dir"
target_given=false
manual=false
from_git=false
release_tag=""
github_repo=https://github.com/lazermin/llmbot.git
stable_tag='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
backup_dir=""
new_files=()
copied=false

managed_files=(bot.py sandbox.py attachments.py dialogues.py access.py evidence.py
    redaction.py credentials.py encrypt-api-key.py telegram_format.py llmbot.service
    llmbot-system.service requirements.txt HELP.md VERSION .env.example install.sh update.sh)

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

update_from_github() (
    command -v git >/dev/null || fail "Для обновления с GitHub установите Git."
    export GIT_TERMINAL_PROMPT=0
    installed=""
    if [[ -f "$target_dir/VERSION" ]]; then
        installed="$(< "$target_dir/VERSION")"
    fi
    if [[ -z "$release_tag" ]]; then
        refs="$(git ls-remote --refs --tags --sort=-version:refname "$github_repo")" ||
            fail "Не удалось получить список тегов GitHub."
        while IFS=$'\t' read -r _ ref; do
            candidate="${ref#refs/tags/}"
            if [[ "$candidate" =~ $stable_tag ]]; then
                release_tag="$candidate"
                break
            fi
        done <<< "$refs"
        [[ -n "$release_tag" ]] || fail "В репозитории нет стабильных тегов vX.Y.Z."
        if [[ "v$installed" =~ $stable_tag ]]; then
            newest="$(printf '%s\n' "v$installed" "$release_tag" | LC_ALL=C sort -Vr)"
            if [[ "${newest%%$'\n'*}" != "$release_tag" ]]; then
                printf 'Установленная версия %s новее тега %s.\n' "$installed" "$release_tag"
                exit 0
            fi
        fi
    fi
    [[ "$release_tag" =~ $stable_tag ]] || fail "Укажите тег формата vX.Y.Z, например v1.4.7."
    if [[ "v$installed" == "$release_tag" ]]; then
        printf 'Версия %s уже установлена.\n' "$installed"
        exit 0
    fi

    release_dir="$(mktemp -d)"
    trap 'rm -rf -- "$release_dir"' EXIT
    git -C "$release_dir" init -q
    git -C "$release_dir" fetch --quiet --depth=1 --no-tags "$github_repo" "refs/tags/$release_tag" ||
        fail "Не удалось скачать тег $release_tag с GitHub."
    git -C "$release_dir" checkout --quiet --detach FETCH_HEAD
    [[ -f "$release_dir/VERSION" && "$(< "$release_dir/VERSION")" == "${release_tag#v}" ]] ||
        fail "Файл VERSION в архиве Git не совпадает с тегом $release_tag."
    [[ -f "$release_dir/update.sh" && -f "$release_dir/install.sh" ]] ||
        fail "В теге $release_tag отсутствуют скрипты установки или обновления."

    printf 'Обновление LLMBot до %s с GitHub.\n' "$release_tag"
    bash "$release_dir/update.sh" "$@"
    printf 'Установлена версия LLMBot %s.\n' "$(< "$target_dir/VERSION")"
    if ! "$manual"; then
        systemctl "${systemctl_scope[@]}" is-active --quiet llmbot.service ||
            fail "Сервис llmbot.service не активен после обновления. Проверьте журнал systemd."
        printf '%s\n' 'Сервис llmbot.service активен.'
    fi
)

restore() {
    trap - ERR
    set +e
    if [[ "$copied" == true && -n "$backup_dir" && -d "$backup_dir" ]]; then
        local file
        for file in "${managed_files[@]}"; do
            if [[ -f "$backup_dir/$file" ]]; then
                cp -a -- "$backup_dir/$file" "$target_dir/$file" >/dev/null 2>&1
            fi
        done
        for file in "${new_files[@]}"; do
            rm -f -- "$target_dir/$file" >/dev/null 2>&1
        done
        if ! "$manual" && [[ -f "$target_dir/.env" ]]; then
            systemctl --user restart llmbot.service >/dev/null 2>&1
        fi
        rm -rf -- "$backup_dir"
        fail "Обновление прервано. Предыдущая версия восстановлена; проверьте статус сервиса."
    fi
    rm -rf -- "$backup_dir"
    fail "Обновление прервано. Проверьте статус сервиса."
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --from-git)
            ! "$from_git" || fail "Параметр --from-git можно указать один раз."
            from_git=true
            shift
            if [[ "$#" -gt 0 && "$1" != -* ]]; then
                release_tag="$1"
                shift
            fi
            ;;
        --target)
            [[ "$#" -ge 2 && -d "$2" ]] || fail "После --target укажите существующий каталог бота."
            target_dir="$(cd -- "$2" && pwd -P)"
            target_given=true
            shift 2
            ;;
        --no-service)
            manual=true
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Использование: bash update.sh [--from-git [vX.Y.Z]] [--target КАТАЛОГ] [--no-service]
  --from-git           Скачать новейший стабильный тег с GitHub.
  --from-git vX.Y.Z    Скачать указанный тег с GitHub.
  --target КАТАЛОГ     Каталог пользовательской или ручной установки.
  --no-service        Обновить установку с ручным запуском.
  -h, --help          Показать справку.

Без --from-git обновление берётся из каталога скрипта.
От root обновляется системная установка в /opt/llmbot.
Для --from-git нужны Git и доступ к github.com/lazermin/llmbot.
При сбое обновления заменённые файлы восстанавливаются из резервной копии.
EOF
            exit 0
            ;;
        *) fail "Неизвестный параметр: $1. См. ./update.sh --help." ;;
    esac
done

if [[ "$EUID" -eq 0 ]] && ! "$manual"; then
    if "$target_given"; then
        fail "Системная установка обновляется в /opt/llmbot. Запустите ./update.sh без --target."
    fi
    [[ -f /etc/llmbot/.env && -f /opt/llmbot/bot.py ]] ||
        fail "Системная установка llmbot не найдена. Для первой установки используйте ./install.sh."
    if "$from_git"; then
        target_dir=/opt/llmbot
        systemctl_scope=()
        update_from_github
        exit 0
    fi
    # install.sh сам делает резервную копию /opt/llmbot и откатывается при сбое.
    exec bash "$source_dir/install.sh"
fi

[[ -f "$target_dir/.env" && -f "$target_dir/bot.py" ]] ||
    fail "Укажите каталог существующего бота через --target или используйте ./install.sh."

if "$from_git"; then
    forwarded=(--target "$target_dir")
    if "$manual"; then forwarded+=(--no-service); fi
    systemctl_scope=(--user)
    update_from_github "${forwarded[@]}"
    exit 0
fi

if [[ "$target_dir" != "$source_dir" ]]; then
    backup_dir="$(mktemp -d)"
    for file in "${managed_files[@]}"; do
        if [[ -f "$target_dir/$file" ]]; then
            cp -a -- "$target_dir/$file" "$backup_dir/$file"
        else
            new_files+=("$file")
        fi
    done
    trap 'restore' ERR
    copied=true
    install -m 0644 -- "$source_dir/"{bot.py,sandbox.py,attachments.py,dialogues.py,access.py,evidence.py,redaction.py,credentials.py,encrypt-api-key.py,telegram_format.py,llmbot.service,llmbot-system.service,requirements.txt,HELP.md,VERSION,.env.example} "$target_dir/"
    install -m 0755 -- "$source_dir/"{install.sh,update.sh} "$target_dir/"
    for config in prompt.txt telegram-format.txt; do
        if [[ ! -e "$target_dir/$config" ]]; then
            install -m 0644 -- "$source_dir/$config" "$target_dir/$config"
        fi
    done
fi

if "$manual"; then
    if ! bash "$target_dir/install.sh" --no-service; then
        restore
    fi
else
    if ! bash "$target_dir/install.sh"; then
        restore
    fi
fi
trap - ERR
rm -rf -- "$backup_dir"
