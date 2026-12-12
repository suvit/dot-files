# Общие just-рецепты для odoo-11 проектов (gitlab.suvit.ru, CI на maintainer-quality-tools).
# Проект ОБЯЗАН определить эти переменные до импорта (just не умеет дефолты
# и запрещает повторное определение):
#
#   TEST_DB      := "taxn-test"   # база по умолчанию для create/drop/recreate и test-рецептов
#   WT_TEMPLATE  := "taxn-test"   # база-шаблон для копий в wt-create
#   PROTECTED_DB := "taxn-test"   # список рабочих баз через пробел (dump-load их не трогает)
#   PROD_HOST    := "prod.example.ru"  # боевой сервер (prod-log-grep, prod-sql)
#   PROD_DB      := "prod_db"          # боевая база для prod-sql
#   PROD_LOG     := "/home/prod/log/odoo.log"  # лог боя для prod-log-grep
#   import '~/.config/just/suvit-odoo.just'
#
# Оригинал лежит в ~/dotfiles/just/, в ~/.config/just/ — симлинк на него.

# ---------------------------------------------------------------------------
# Вспомогательное

# Дистрибутив боя для prod-code-status (git clone с исполняемым кодом).
# Не параметр проекта: путь — дефолт роли project-odoo (odoo_common_dir/dist),
# формула /home/{PROD_SSH_USER}/.local/share/Odoo/dist/{имя главного репо},
# имя репо — из remote.origin.url ({{}} в присваивании и env в backtick не
# работают — только конкатенация + с обычной переменной). Проекту PROD_DIST
# задавать НЕ нужно (повторное определение роняет just); кастомный odoo_home
# на бою — править формулу тут.
PROD_DIST := "/home/" + PROD_SSH_USER + "/.local/share/Odoo/dist/" + `basename -s .git "$(git config --get remote.origin.url)" || echo unknown`

# Параметры подключения к БД из local.conf (env DB_* имеют приоритет).
# Используется внутри other-рецептов: just --quiet db-env
[private]
[positional-arguments]
db-env *_:
    #!/usr/bin/env bash
    conf_val() { grep -E "^[[:space:]]*$1 = " local.conf | head -1 | cut -d'=' -f2 | xargs; }
    echo "DB_HOST=${DB_HOST:-$(conf_val db_host)}"
    echo "DB_PORT=${DB_PORT:-$(conf_val db_port)}"
    echo "DB_USER=${DB_USER:-$(conf_val db_user)}"
    echo "DB_PASSWORD=${DB_PASSWORD:-$(conf_val db_password)}"

# ---------------------------------------------------------------------------
# Базы данных

# Создать тестовую базу (параметры из local.conf)
[positional-arguments]
create-test-db db="":
    #!/usr/bin/env bash
    set -e
    DB="{{db}}"; [ -z "$DB" ] && DB="{{TEST_DB}}"
    eval "$(just --quiet db-env)"
    export PGPASSWORD="$DB_PASSWORD"
    createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB" 2>/dev/null \
        || echo "База уже существует: $DB"

# Удалить базу с принудительным отключением подключений
[positional-arguments]
drop-test-db db="":
    #!/usr/bin/env bash
    set -e
    DB="{{db}}"; [ -z "$DB" ] && DB="{{TEST_DB}}"
    eval "$(just --quiet db-env)"
    export PGPASSWORD="$DB_PASSWORD"
    if psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -tAc \
        "SELECT 1 FROM pg_database WHERE datname = '$DB'" | grep -q 1; then
        psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c \
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND pid <> pg_backend_pid()" > /dev/null
        dropdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB"
        echo "База удалена: $DB"
    else
        echo "Базы нет: $DB"
    fi

# Пересоздать тестовую базу (имя — TEST_DB проекта)
recreate-test-db:
    #!/usr/bin/env bash
    set -e
    DB="{{TEST_DB}}"
    eval "$(just --quiet db-env)"
    export PGPASSWORD="$DB_PASSWORD"
    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND pid <> pg_backend_pid()" > /dev/null 2>&1 || true
    dropdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB" 2>/dev/null || true
    createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB"
    echo "База пересоздана: $DB"

# Клон живой базы: в отличие от createdb -T <шаблон> не требует свободности источника
# (wt-create с базой отключает подключения к шаблону — тут наоборот, источник не трогаем).
# pg-инструменты берём из контейнера postgresdb16: хостовый pg_dump старее серверного PG16
# и в пайпе абортится молча — pipefail обязателен.
#   just db-clone <база> <база>_scratch
[positional-arguments]
db-clone src dst:
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just --quiet db-env)"
    createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "{{dst}}"
    docker exec -e DB_USER="$DB_USER" -e PGPASSWORD="$DB_PASSWORD" postgresdb16 \
        sh -c 'pg_dump -U "$DB_USER" -d "$1" -Fc | pg_restore -U "$DB_USER" -d "$2" --no-owner' _ "{{src}}" "{{dst}}"
    echo "Склонировано: {{src}} -> {{dst}}"

# Раскатать дамп базы (plain SQL, голый или .gz, в т.ч. снятый с pg_dump -C)
# в ЛОКАЛЬНУЮ postgres (параметры из local.conf).
# Имя базы по умолчанию — из имени файла: <база>_dev_2026-10-02.gz -> <база>_dev
# Примеры:
#   just dump-load ~/Downloads/dump.gz          # новая база с именем из файла
#   just dump-load ~/Downloads/dump.gz my_base  # в базу my_base
#   FRESH=1 just dump-load dump.gz my_base      # пересоздать my_base и залить заново
#   FORCE=1 just dump-load dump.gz base11       # в рабочую базу (по умолчанию запрещено)
# Повторный раскат в существующую базу даёт ДУБЛИКАТЫ (PK/констрейнты дампом создаются
# только в конце) — поэтому занятую базу рецепт не трогает: FRESH=1 или другое имя.
# Ловушка дампов -C: внутри CREATE DATABASE и \connect "<имя>" без подмены имени psql
# переключается на базу из дампа и пишет в неё. Рецепт подменяет.
# Идёт под nice 19 + best-effort 7 (idle-класс IO): машина не встаёт колом.
# Перед раскатом в базу, на которой крутится odoo, odoo лучше остановить.
[positional-arguments]
dump-load file db="":
    #!/usr/bin/env bash
    set -u
    FILE="$1"
    [ -f "$FILE" ] || { echo "Нет файла: $FILE"; exit 1; }
    eval "$(just --quiet db-env)"

    BASE_NAME="$(basename "$FILE")"
    DEFAULT_DB="${BASE_NAME%.gz}"
    DEFAULT_DB="${DEFAULT_DB%.sql}"
    DEFAULT_DB="${DEFAULT_DB%.dump}"
    DB="${2:-$DEFAULT_DB}"
    case "$DB" in *[!A-Za-z0-9_.-]*) echo "Некорректное имя базы: $DB"; exit 1;; esac

    # защита рабочих баз: активный db_name из local.conf и список PROTECTED_DB — только с FORCE=1
    ACTIVE_DB="$(grep -E '^[[:space:]]*db_name[[:space:]]*=' local.conf | head -1 | cut -d'=' -f2 | xargs || true)"
    for P in {{PROTECTED_DB}} "$ACTIVE_DB"; do
        if [ -z "${FORCE:-}" ] && [ "$DB" = "$P" ]; then
            echo "База $DB — рабочая. Перезалив только по команде: FORCE=1 just dump-load ..."
            exit 1
        fi
    done

    head_dump() { case "$FILE" in *.gz) gunzip -c "$FILE" 2>/dev/null;; *) head -c 400000 "$FILE";; esac | head -c 400000; }
    if [ "$(head_dump | head -c 5)" = "PGDMP" ]; then
        echo "Это дамп формата -Fc (custom, магия PGDMP) — dump-load раскатывает только plain SQL."
        echo "pg_restore PG16 из контейнера: docker cp '$FILE' postgresdb16:/tmp/ && docker exec postgresdb16 pg_restore -U <DB_USER> -d <база> --no-owner -j 4"
        exit 1
    fi
    SRC_DB="$(head_dump | sed -n 's/^CREATE DATABASE "\([^"]*\)".*/\1/p' | head -1)"
    if [ -n "$SRC_DB" ]; then
        echo "Дамп с -C (встроенное имя базы: $SRC_DB) — переименовываю в $DB"
    else
        echo "Дамп без CREATE DATABASE — грузу прямо в $DB"
    fi

    export PGPASSWORD="$DB_PASSWORD"
    if psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -At \
         -c "select 1 from pg_database where datname = '$DB'" | grep -q '^1$'; then
        if [ -n "${FRESH:-}" ]; then
            echo "FRESH=1 — пересоздаю $DB, данные заменяются дампом"
            dropdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB"
        else
            echo "База $DB уже существует. Второй раскат в неё удвоит строки (PK создаются"
            echo "только в конце дампа, незащищённые COPY допишут дубли)."
            echo "Заново: FRESH=1 just dump-load $FILE $DB; или укажи другое имя."
            exit 1
        fi
    fi
    createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB"

    LOG="/tmp/dump_load_${DB}_$(date +%Y%m%d_%H%M%S).log"
    if [ -n "$SRC_DB" ]; then
        { case "$FILE" in *.gz) gunzip -c "$FILE";; *) cat "$FILE";; esac \
          | awk -v src="$SRC_DB" -v db="$DB" '
              $0 == "CREATE DATABASE \"" src "\"" { print "CREATE DATABASE \"" db "\""; next }
              $0 == "\\connect \"" src "\""       { print "\\connect \"" db "\""; next }
              { print }'; } \
        | nice -n 19 ionice -c2 -n7 psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" \
            -d "$DB" -q -v ON_ERROR_STOP=0 \
            -c "SET synchronous_commit = off; SET maintenance_work_mem = '256MB'; SET work_mem = '64MB'" \
            -f /dev/stdin > "$LOG" 2>&1
    else
        { case "$FILE" in *.gz) gunzip -c "$FILE";; *) cat "$FILE";; esac; } \
        | nice -n 19 ionice -c2 -n7 psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" \
            -d "$DB" -q -v ON_ERROR_STOP=0 \
            -c "SET synchronous_commit = off; SET maintenance_work_mem = '256MB'; SET work_mem = '64MB'" \
            -f /dev/stdin > "$LOG" 2>&1
    fi

    ERR_N=$(grep -c "ERROR" "$LOG" 2>/dev/null || true)
    TABLES=$(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" -At -c "select count(*) from pg_class where relkind='r'" 2>/dev/null)
    SIZE=$(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -At -c "select pg_size_pretty(pg_database_size('$DB'))" 2>/dev/null)
    echo "Готово: база $DB, таблиц: ${TABLES:-?}, размер ${SIZE:-?}, ошибок в логе: ${ERR_N:-?} (см. $LOG)"
    echo "Проверь полноту count(*) на поздних по порядку таблицах."
    echo "Если раскат оборвался — не повторяй в ту же базу: FRESH=1 just dump-load $FILE $DB"

# ---------------------------------------------------------------------------
# Worktree

# Создать worktree + копию local.conf с путями до worktree.
# Если <имя> — существующая ветка (локальная или origin), worktree подключится
# к ней: удобно проверять задачи сотрудников (база — по второму аргументу).
# База: только если указана — копия из шаблона WT_TEMPLATE (env WT_TEMPLATE
# перекрывает проект), имя пишется в флаг .wt-db (для wt-remove).
# Примеры:
#   just wt-create my_wt              # только worktree, без базы
#   just wt-create my_wt my_base      # worktree + база my_base (копия шаблона)
#   just wt-create ivan_fix review_ivan   # worktree на ветке коллеги + база
#   WT_TEMPLATE=other_db just wt-create my_wt my_base   # другой шаблон базы
[positional-arguments]
wt-create name db="":
    #!/usr/bin/env bash
    set -e
    NAME="$1"
    DB="$2"
    WT_DIR=".claude/worktrees/$NAME"
    WT_DIR_ABS="$PWD/$WT_DIR"
    TEMPLATE="{{env_var_or_default('WT_TEMPLATE', WT_TEMPLATE)}}"

    if [ -e "$WT_DIR" ]; then
        echo "Worktree уже существует: $WT_DIR"
        exit 1
    fi
    [ -f local.conf ] || { echo "Нет local.conf в основной папке — нечего копировать"; exit 1; }

    # 1. Worktree + ветка: локальная; если её нет — с сервера (ревью); только если
    #    нет нигде — новая
    if git show-ref --verify --quiet "refs/heads/$NAME"; then
        echo "Ветка $NAME существует локально — подключаю worktree к ней"
        git worktree add "$WT_DIR" "$NAME"
    else
        git fetch origin "$NAME" 2>/dev/null || true
        if git show-ref --verify --quiet "refs/remotes/origin/$NAME"; then
            echo "Ветки $NAME локально нет — беру с сервера (origin/$NAME)"
            git branch --track "$NAME" "origin/$NAME"
            git worktree add "$WT_DIR" "$NAME"
        else
            git worktree add -b "$NAME" "$WT_DIR"
        fi
    fi

    # 2. local.conf: копия; путь worktree первым в addons_path, чтобы модули
    #    брались из worktree, а не из основной папки/симлинка; и имя базы
    cp local.conf "$WT_DIR/local.conf"
    REPO_REAL="$(readlink -f .)"
    sed -i "s|$REPO_REAL|$WT_DIR_ABS|g" "$WT_DIR/local.conf"
    sed -i "s|^addons_path = |addons_path = $WT_DIR_ABS,\n    |" "$WT_DIR/local.conf"

    # 3. Копия базы из шаблона (шаблон должен быть свободен от подключений)
    if [ -n "$DB" ]; then
        sed -i -E "s|^#? ?db_name = .*|db_name = $DB|" "$WT_DIR/local.conf"
        echo "$DB" > "$WT_DIR/.wt-db"

        eval "$(just --quiet db-env)"
        export PGPASSWORD="$DB_PASSWORD"
        PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER")

        if ! "${PSQL[@]}" -tAc "SELECT 1 FROM pg_database WHERE datname = '$TEMPLATE'" | grep -q 1; then
            echo "Шаблон базы не найден: $TEMPLATE"
            exit 1
        fi
        if "${PSQL[@]}" -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB'" | grep -q 1; then
            echo "База уже существует, пропускаю создание: $DB"
        else
            echo "Отключаю подключения к шаблону $TEMPLATE (запущенный на нём odoo отвалится)"
            "${PSQL[@]}" -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$TEMPLATE' AND pid <> pg_backend_pid()" >/dev/null
            sleep 1
            createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -T "$TEMPLATE" "$DB"
            echo "База $DB создана из шаблона $TEMPLATE"
        fi
    fi

    echo ""
    echo "Worktree готов: $WT_DIR"
    echo "Дальше — команды just запускать из папки worktree:"
    echo "  cd $WT_DIR"
    echo "  just run-odoo              # из worktree возьмёт venv основной папки, конфиг — местный"

# Наладить local.conf в существующем worktree (созданном руками или EnterWorktree,
# без wt-create): пути → worktree, worktree первым в addons_path. Без этого
# odoo из worktree грузит модули основного чекаута и тесты молча гоняются на чужом коде.
# Идемпотентно: существующий local.conf правит, отсутствующий копирует из основной папки.
# Пример: just wt-conf my_wt
[positional-arguments]
wt-conf name:
    #!/usr/bin/env bash
    set -e
    NAME="$1"
    WT_DIR=".claude/worktrees/$NAME"
    WT_DIR_ABS="$PWD/$WT_DIR"
    [ -d "$WT_DIR" ] || { echo "Нет worktree: $WT_DIR"; exit 1; }
    [ -f local.conf ] || { echo "Нет local.conf в основной папке — нечего копировать"; exit 1; }
    [ -f "$WT_DIR/local.conf" ] || cp local.conf "$WT_DIR/local.conf"
    REPO_REAL="$(readlink -f .)"
    # Замена путей только в строках, где worktree ещё не прописан (иначе задвоение хвоста)
    sed -i "\|$WT_DIR_ABS|!s|$REPO_REAL|$WT_DIR_ABS|g" "$WT_DIR/local.conf"
    grep -q "$WT_DIR_ABS" "$WT_DIR/local.conf" || \
        sed -i "s|^addons_path = |addons_path = $WT_DIR_ABS,\n    |" "$WT_DIR/local.conf"
    echo "local.conf в $WT_DIR настроен: worktree первым в addons_path"

# Удалить worktree (+ копию базы, если она создавалась через wt-create).
# Имя базы берётся из файла-флага .wt-db внутри worktree; второй аргумент задаёт базу явно
# Примеры:
#   just wt-remove my_wt          # worktree + база из флага .wt-db (если была)
#   just wt-remove my_wt my_base  # worktree + база my_base (даже если флага нет)
[positional-arguments]
wt-remove name db="":
    #!/usr/bin/env bash
    set -e
    NAME="$1"
    DB="$2"
    WT_DIR=".claude/worktrees/$NAME"

    # 1. Имя базы: из аргумента или из файла-флага
    if [ -z "$DB" ] && [ -f "$WT_DIR/.wt-db" ]; then
        DB="$(cat "$WT_DIR/.wt-db" | xargs)"
        echo "Найден флаг базы: $DB"
    fi

    # 2. Защита: коммиты, которых нет на сервере — стоп
    if [ -d "$WT_DIR" ]; then
        HEAD_SHA="$(git -C "$WT_DIR" rev-parse HEAD)"
        if ! git branch -r --contains "$HEAD_SHA" | grep -q .; then
            echo "В $NAME есть коммиты, которых нет на сервере. Сначала git push."
            exit 1
        fi
    else
        git worktree prune
    fi

    # 3. Worktree (--force из-за копий local.conf/.wt-db, они не в git)
    if [ -d "$WT_DIR" ]; then
        git worktree remove --force "$WT_DIR"
        echo "Worktree удалён: $WT_DIR"
    fi

    # 4. Локальная ветка
    if git branch -D "$NAME" 2>/dev/null; then
        echo "Ветка удалена: $NAME"
    fi

    # 5. Копия базы
    if [ -n "$DB" ]; then
        if [ ! -f local.conf ]; then
            echo "Не найден local.conf — параметры БД неизвестны, базу $DB не трогаю"
            exit 0
        fi
        eval "$(just --quiet db-env)"
        export PGPASSWORD="$DB_PASSWORD"
        PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER")

        if "${PSQL[@]}" -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB'" | grep -q 1; then
            "${PSQL[@]}" -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND pid <> pg_backend_pid()" >/dev/null
            sleep 1
            dropdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB"
            echo "База удалена: $DB"
        else
            echo "База не существует: $DB"
        fi
    fi

# Сбросить ветку worktree на свежую базовую (11.0): fetch, несившее — в /tmp
# (патч незакоммиченного, архив untracked, тег wt-backup-* на локальные коммиты),
# reset --hard, чистка untracked. local.conf/.wt-db/база не трогаются.
# Перед сбросом ветка wt ставится на имя worktree (checkout -B <имя>):
# подлива двигает именно её; прежняя ветка (задачная, для MR) остаётся
# нетронутой на своих коммитах.
# Несившее после сброса вносить заново по свежим файлам и перегонять тесты
# (соседние строки и сигнатуры могли измениться в чужих мержах).
# База: origin/11.0, env WT_RESET_BASE перекрывает (другой репо).
# Из основной папки или из самого worktree. Из корня wt имя можно не указывать —
# выводится из cwd; из общей папки имя обязательно. Пример: just wt-reset ai-work3
[positional-arguments]
wt-reset name="":
    #!/usr/bin/env bash
    set -e
    NAME="$1"
    MAIN_DIR="$(cd "$(git rev-parse --git-common-dir)/.." && pwd)"
    # Без имени — взять из cwd, если мы внутри worktree (явный аргумент сильнее)
    if [ -z "$NAME" ]; then
        TOP="$(git rev-parse --show-toplevel 2>/dev/null || true)"
        case "$TOP" in
            */.claude/worktrees/*) NAME="$(basename "$TOP")" ;;
        esac
    fi
    [ -n "$NAME" ] || { echo "Нет имени: запусти из корня worktree или укажи явно — just wt-reset <имя>"; exit 1; }
    cd "$MAIN_DIR"
    WT_DIR=".claude/worktrees/$NAME"
    [ -d "$WT_DIR" ] || { echo "Нет worktree: $WT_DIR"; exit 1; }
    BASE="${WT_RESET_BASE:-origin/11.0}"
    REMOTE="${BASE%%/*}"
    BASE_BRANCH="${BASE#*/}"

    echo "Fetch $REMOTE $BASE_BRANCH..."
    # ssh-сервер сбрасывает kex при частых подключениях из нескольких wt подряд:
    # одиночный fetch падает kex_exchange_identification ДО всех действий рецепта
    # (урок ретро 08.12: два таких падения подряд за утро)
    n=0
    until git fetch "$REMOTE" "$BASE_BRANCH"; do
        n=$((n+1)); [ $n -ge 3 ] && { echo "fetch не прошёл после 3 попыток"; exit 1; }
        sleep 3
    done

    STEM="/tmp/wt-reset-$NAME-$(date +%Y%m%d-%H%M%S)"
    STEM_USED=""
    CLEAN=""

    # 1. Незакоммиченное и untracked — в /tmp
    if [ -n "$(git -C "$WT_DIR" status --porcelain)" ]; then
        mkdir -p "$STEM"
        STEM_USED=1
        if [ -n "$(git -C "$WT_DIR" status --porcelain --untracked-files=no)" ]; then
            git -C "$WT_DIR" diff HEAD > "$STEM/branch.patch"
            echo "  Незакоммиченные правки: $STEM/branch.patch"
        fi
        if git -C "$WT_DIR" ls-files --others --exclude-standard | grep -q .; then
            (cd "$WT_DIR" && git ls-files --others --exclude-standard -z | tar czf "$STEM/untracked.tgz" --null -T -)
            echo "  Untracked-файлы: $STEM/untracked.tgz"
            CLEAN=1
        fi
    fi

    # 2. Локальные коммиты вне базы — тег + патч (wt-remove их не простит)
    if [ "$(git -C "$WT_DIR" rev-list --count "$BASE..HEAD")" -gt 0 ]; then
        mkdir -p "$STEM"
        STEM_USED=1
        TAG="wt-backup-$NAME-$(date +%Y%m%d-%H%M%S)"
        git -C "$WT_DIR" tag "$TAG" HEAD
        git -C "$WT_DIR" diff "$BASE"...HEAD > "$STEM/commits.patch"
        echo "  Локальные коммиты: тег $TAG, патч $STEM/commits.patch"
    fi

    # 2b. Ветка wt = имя worktree: подлива (reset) двигает именно её, а не какую есть.
    #     Задачная ветка (для MR) остаётся на своих коммитах с своим именем.
    CUR="$(git -C "$WT_DIR" branch --show-current)"
    if [ "$CUR" != "$NAME" ]; then
        if git -C "$WT_DIR" show-ref --verify --quiet "refs/heads/$NAME"; then
            if [ "$(git -C "$WT_DIR" rev-list --count "$BASE..refs/heads/$NAME")" -gt 0 ] \
               && [ "$(git -C "$WT_DIR" rev-parse "refs/heads/$NAME")" != "$(git -C "$WT_DIR" rev-parse HEAD)" ]; then
                TAG="wt-backup-$NAME-oldbranch-$(date +%Y%m%d-%H%M%S)"
                git -C "$WT_DIR" tag "$TAG" "refs/heads/$NAME"
                echo "  Прежняя ветка $NAME (не HEAD): тег $TAG"
            fi
        fi
        git -C "$WT_DIR" checkout -B "$NAME" HEAD
        echo "  Ветка: ${CUR:-detached} -> $NAME (прежняя не тронута)"
    fi

    # 3. Сброс на свежую базу; ignored (local.conf, .wt-db, .odoo-data) clean не трогает
    git -C "$WT_DIR" reset --hard "$BASE"
    if [ -n "$CLEAN" ]; then
        git -C "$WT_DIR" clean -fd
    fi

    echo ""
    BR="$(git -C "$WT_DIR" branch --show-current)"
    if [ -n "$BR" ]; then
        echo "Готово: $WT_DIR, ветка $BR на $BASE ($(git -C "$WT_DIR" rev-parse --short HEAD))"
    else
        echo "Готово: $WT_DIR, detached HEAD на $BASE ($(git -C "$WT_DIR" rev-parse --short HEAD))"
    fi
    if [ -n "$STEM_USED" ]; then
        echo "Несившее сохранено в $STEM — внеси заново по свежим файлам и перегони тесты"
    fi

# ---------------------------------------------------------------------------
# CI

# Проверить .gitlab-ci.yml без пуша: YAML валиден, каждый script-блок проходит
# bash -n, apt-вызовы только под which-guard (buster в CI-образе EOL).
check-ci:
    #!/usr/bin/env bash
    set -e
    python3 - <<'PYEOF'
    import sys, yaml, subprocess, tempfile, os
    d = yaml.safe_load(open('.gitlab-ci.yml'))
    jobs = [k for k, v in d.items() if isinstance(v, dict) and 'script' in v]
    if not jobs:
        sys.exit('нет джоб со script в .gitlab-ci.yml')
    for job in jobs:
        joined = '\n'.join(d[job]['script'])
        f = tempfile.NamedTemporaryFile('w', suffix='.sh', delete=False)
        f.write(joined); f.close()
        r = subprocess.run(['bash', '-n', f.name], capture_output=True, text=True)
        os.unlink(f.name)
        if r.returncode != 0:
            sys.exit(f'{job}: bash -n: {r.stderr.strip()}')
        print(f'{job}: OK')
    apt_lines = [l for l in open('.gitlab-ci.yml') if 'apt-get' in l and 'which' not in l]
    print('apt-get вне which-guard строк:', len(apt_lines))
    if apt_lines:
        sys.exit(1)
    PYEOF

# Grep лога боя (PROD_LOG проекта) без «Запрос:»-простыней.
# PROD_SSH_USER обязателен и свой у каждого проекта — export в justfile проекта
# (юзер боевого инстанса: без sudo, psql по peer-auth с ролью своего инстанса).
# Permission denied под этим юзером = его ssh-ключ на бою не заведён:
# точечный прогон `just play <плейбук> -t ssh` (роль project, files/keys/*.pub).
# Время в логе — UTC. Пример: just prod-log-grep 'cannot follow twice'
# Разовые перекрытия — env: PROD_LOG=/path PROD_HOST=хост just prod-log-grep ...
[positional-arguments]
prod-log-grep pattern:
    #!/usr/bin/env bash
    # Паттерн идёт в base64 (как SQL в prod-sql): слои кавычек ssh съедали
    # двойные кавычки паттерна — поиск по 'bad query: UPDATE "table"' молча
    # не находил (урок E154, 02.12.2026).
    b64=$(printf '%s' "$1" | base64 -w0)
    ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "grep -Ein -- \"\$(echo ${b64} | base64 -d)\" ${PROD_LOG:-{{PROD_LOG}}} | grep -v Запрос | cut -c1-300 | tail -50"

# Диапазон строк лога боя целиком (номера строк — из prod-log-grep):
# полный трейс исключения, который prod-log-grep режет до 300 символов.
# Пример: just prod-log-trace 103350 103490
prod-log-trace from to:
    #!/usr/bin/env bash
    ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "sed -n '{{from}},{{to}}p' ${PROD_LOG:-{{PROD_LOG}}} | grep -v Запрос | cut -c1-2000"

# Как prod-log-trace, но СО строками «Запрос» — это SQL-лог: видно, какие
# таблицы читал вызов (что делал запрос). Атрибуции юзера/URL в логе нет:
# werkzeug access-лог выключен, call_kw пишется только для медленных.
# Пример: just prod-log-req 103350 103490
prod-log-req from to:
    #!/usr/bin/env bash
    ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "sed -n '{{from}},{{to}}p' ${PROD_LOG:-{{PROD_LOG}}} | cut -c1-2000"

# Read-only SQL в боевую базу PROD_DB на хосте PROD_HOST: запрос выполняется
# в READ ONLY транзакции — любой DML/DDL упадёт на стороне PG.
# Ходят под PROD_SSH_USER (обязателен, export в justfile проекта): psql по
# peer-auth с ролью одноимённой ОС-юзеру — права только на свою базу
# инстанса; другая база/инстанс на хосте — соответствующий юзер.
# Данные для тикетов, которые закрыты ACL бота.
# Пример: just prod-sql "SELECT id, name FROM res_partner WHERE id = 1"
# Теги BEGIN/ROLLBACK стрипаются на выводе (урок 01.12: читатели вручную
# седили первую/последнюю строку); при ошибке psql — сырой вывод + exit-код.
# Чужая база того же инстанса — env-перекрытием: PROD_DB=11_archive just prod-sql ...
# (урок E48: PROD_DB=... just ... без env_var-декларации молча шёл в дефолтную базу).
[positional-arguments]
prod-sql *sql:
    #!/usr/bin/env bash
    # SQL идёт в base64: он проходит два слоя кавычек (локальный bash и
    # ssh "psql -c \"...\""), и внутренние двойные кавычки колонок ("end")
    # на удалённой стороне закрывали строку -c — syntax error по голому
    # ключевому слову (урок E154, 02.12.2026).
    # ВНИМАНИЕ: обёртка read-only (BEGIN TRANSACTION READ ONLY ... ROLLBACK):
    # DDL (ALTER TABLE ...), VACUUM и прочее вне SELECT через неё МОЛЧА
    # откатывается — применять только напрямую
    # ssh "$PROD_SSH_USER@$host" psql "$db" -c '...' (урок ретро 08.12.2026,
    # PG-тюнинг боя). Чтение - оставаться здесь.
    query=$(printf 'BEGIN TRANSACTION READ ONLY; %s; ROLLBACK' "$*" | base64 -w0)
    if out=$(ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "psql ${PROD_DB:-{{PROD_DB}}} -At -F' | ' -c \"\$(echo ${query} | base64 -d)\""); then
        rows=$(printf '%s\n' "$out" | sed '1d;$d')
        # Пустой вывод = 0 строк: без маркера неотличим от сбоя (урок E251, 08.12.2026)
        if [ -n "$rows" ]; then
            printf '%s\n' "$rows"
        else
            echo '0 строк'
        fi
    else
        status=$?
        printf '%s\n' "$out" >&2
        exit "$status"
    fi

# Колонки таблицы на бою (information_schema) — перед SQL к незнакомой таблице,
# чтобы не угадывать имена/типы колонок вслепую.
# Пример: just prod-cols format_param_value
prod-cols table:
    #!/usr/bin/env bash
    query="SELECT column_name, data_type FROM information_schema.columns WHERE table_name='{{table}}' ORDER BY ordinal_position"
    ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "psql ${PROD_DB:-{{PROD_DB}}} -At -F' | ' -c \"${query}\""

# «Правки влиты?» одним вызовом: HEAD дистрибутива боя (PROD_DIST — git clone,
# где живёт исполняемый код) против origin/11.0, время выката (.git/FETCH_HEAD)
# и старта odoo-процесса (/proc/<pid>). Код в процессе равен коду в GitLab
# только при выкате ПОСЛЕ мержа + рестарте odoo — иначе бой строит старым
# кодом (урок 0585: «изменения влиты» при неперезапущенном процессе).
# Пример: just prod-code-status
prod-code-status:
    #!/usr/bin/env bash
    set -euo pipefail
    git fetch -q origin 11.0
    local_head=$(git rev-parse --short=10 origin/11.0)
    echo "origin/11.0: ${local_head} (локально)"
    read -r dist_head pulled started < <(ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "
        d=${PROD_DIST:-{{PROD_DIST}}}
        # pgrep -u: на хосте несколько odoo разных юзеров (mrp-11/mrp-19/archive);
        # без якоря head -1 брал чужой процесс и odoo старт врал (урок E154, 02.12.2026)
        p=\$(pgrep -u ${PROD_SSH_USER} -f odoo-bin | head -1)
        echo \"\$(git -C \$d rev-parse --short=10 HEAD) \$(stat -c %Y \$d/.git/FETCH_HEAD 2>/dev/null || echo 0) \$(stat -c %Y /proc/\${p:?odoo-bin не найден})\"")
    echo "dist HEAD:  ${dist_head}"
    if [ "${pulled}" = "0" ]; then
        echo "выкат:      не было (нет FETCH_HEAD)"
    else
        echo "выкат:      $(date -d @${pulled} '+%d.%m %H:%M')"
    fi
    echo "odoo старт: $(date -d @${started} '+%d.%m %H:%M')"
    if [ "${dist_head}" = "${local_head}" ]; then
        echo "dist == origin/11.0: ДА"
    else
        echo "dist == origin/11.0: НЕТ — нужен git pull в dist"
    fi

# ---------------------------------------------------------------------------
# Тесты модуля в мини-базе

# Тесты ОДНОГО модуля в свежей demo мини-базе. Только для модулей с лёгкими
# зависимостями (suvit_*); формат-модули тянут полграфа — им test-unit проекта
# на клоне тестовой базы.
# Почему мини-база, а не -u на копии боя: update_list втягивает всю очередь
# отставших версий и падает на чужих констрейнтах (урок E48, 02.12.2026).
# Почему demo: v11 гоняет тесты только при has_demo (loading.py:209) — БД без
# demo молча пропускает все тесты при зелёном прогоне (урок E48: два «зелёных»
# круга без единого теста). Страж «Ran N tests» — как в test-unit формата:
# в логе нет маркера = красный, независимо от exit-кода odoo.
# Для worktree — второй аргумент: свой conf с путём worktree первым в
# addons_path (скопировать local.conf проекта).
# Пример: just test-module suvit_sentry
#         just test-module suvit_sentry /tmp/wt-e48-odoo.conf
test-module module conf="local.conf":
    #!/usr/bin/env bash
    set -euo pipefail
    [ -f "{{conf}}" ] || { echo "Нет {{conf}} — запускать из корня проекта или указать conf"; exit 1; }
    if [ -z "${_SVD_LIMITED:-}" ] && command -v systemd-run >/dev/null && [ -n "${XDG_RUNTIME_DIR:-}" ]; then
        exec systemd-run --user --scope -p MemoryMax=2G -p CPUQuota=50% \
            env _SVD_LIMITED=1 "$0" test-module "{{module}}" "{{conf}}"
    fi
    MAIN_DIR="$(cd "$(git rev-parse --git-common-dir)/.." && pwd)"
    [ "$PWD" = "$MAIN_DIR" ] || export PIPENV_PIPFILE="$MAIN_DIR/Pipfile"
    eval "$(just --quiet db-env)"
    DB="test_module_{{module}}"
    export PGPASSWORD="$DB_PASSWORD"
    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
        -c "DROP DATABASE IF EXISTS \"$DB\"" >/dev/null
    TEST_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
    TEST_LOG="/tmp/test-module-{{module}}-$(git branch --show-current | tr / -).log"
    RC=0
    TEST_QUEUE_JOB_NO_DELAY=1 PYTHONBREAKPOINT="builtins.RuntimeError" \
        pipenv run odoo -c "{{conf}}" -d "$DB" -i "{{module}}" --test-enable --stop-after-init \
        --xmlrpc-port "$TEST_PORT" --log-level=warn --log-handler=odoo.addons:INFO 2>&1 \
        | tee "$TEST_LOG" || RC=$?
    if ! grep -qE "Ran [0-9]+ tests?" "$TEST_LOG"; then
        echo "ТЕСТЫ НЕ ЗАПУСКАЛИСЬ (в логе нет 'Ran N tests') — проверь addons_path в conf и demo-режим (v11: без demo тесты не гоняются)"
        RC=1
    fi
    if grep -q "At least one test failed" "$TEST_LOG"; then
        grep -m1 -A6 "FAILED\|AttributeError\|bad query" "$TEST_LOG" | cut -c1-400 || true
        RC=1
    fi
    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
        -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND pid <> pg_backend_pid()" >/dev/null 2>&1 || true
    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
        -c "DROP DATABASE IF EXISTS \"$DB\"" >/dev/null
    exit "$RC"
    if [ "${pulled}" -gt "${started}" ]; then
        echo "выкат после старта odoo: НУЖЕН РЕСТАРТ"
    else
        echo "рестарт не требуется (выкат до старта процесса)"
    fi

# Статус CI-пайплайна gitlab.suvit.ru по sha ветки (дефолт HEAD): вердикт
# + красные джобы. Ретро 07.12 (e190): рукописные /tmp-опросники собирались
# заново каждую волну. Проект берётся из origin текущего репо.
# Пример: just ci-status            # HEAD текущего репо
#         just ci-status 09c235da6e
[positional-arguments]
ci-status SHA="":
    #!/usr/bin/env bash
    set -euo pipefail
    sha=${1:-$(git rev-parse HEAD)}
    remote=$(git remote get-url origin | sed -E 's#.*gitlab\.suvit\.ru[:/]##; s#\.git$##')
    proj=$(python3 -c "import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=''))" "$remote")
    glab api "projects/$proj/repository/commits/$sha/statuses" 2>/dev/null | python3 -c '
    import json, sys
    d = json.load(sys.stdin)
    if not d:
        print("VERDICT: NO-PIPELINE (не создан или sha не пушен)")
        raise SystemExit
    st = [x.get("status") for x in d]
    for x in d:
        if x.get("status") == "failed":
            print("FAIL", x.get("name"))
    if any(s == "failed" for s in st):
        print("VERDICT: FAILED")
    elif all(s in ("success", "skipped") for s in st):
        print("VERDICT: SUCCESS")
    else:
        print("VERDICT: RUNNING")'

# Ждать вердикта CI: опрос ci-status каждые 10 мин, максимум 4 ч.
# Пример: just ci-watch            # HEAD
#         just ci-watch 09c235da6e
[positional-arguments]
ci-watch SHA="":
    #!/usr/bin/env bash
    set -euo pipefail
    sha=${1:-$(git rev-parse HEAD)}
    for i in $(seq 1 24); do
      sleep 600
      out=$(just --quiet ci-status "$sha" || true)
      echo "poll $i: $(echo "$out" | /usr/bin/grep VERDICT || echo '?')"
      if echo "$out" | grep -q "VERDICT: SUCCESS"; then echo "$out"; exit 0; fi
      if echo "$out" | grep -q "VERDICT: FAILED"; then echo "$out"; exit 1; fi
    done
    echo "VERDICT: TIMEOUT-4H"; exit 1

# Топ активных запросов на бою (pg_stat_activity): кто выполняется прямо
# сейчас, с ожиданиями и возрастом запроса. Ретро 08.12.2026 (mailmsg:
# поллинг pg_stat_activity собирался руками трижды за сессию).
# Пример: just prod-activity          # один снапшот
#         just prod-activity 5        # 5 снапшотов с паузой 2 с
prod-activity shots="1":
    #!/usr/bin/env bash
    i=0
    while [ "$i" -lt "{{shots}}" ]; do
        echo "=== $(date +%H:%M:%S) ==="
        ssh ${PROD_SSH_USER:?задайте export PROD_SSH_USER в justfile проекта}@${PROD_HOST:-{{PROD_HOST}}} "psql ${PROD_DB:-{{PROD_DB}}} -At -c \"SELECT pid || ' | ' || state || ' | ' || coalesce((now()-query_start)::text,'') || ' | ' || coalesce(wait_event_type,'') || '/' || coalesce(wait_event,'') || ' | ' || left(regexp_replace(query, '[[:cntrl:]]+', ' ', 'g'), 160) FROM pg_stat_activity WHERE backend_type='client backend' AND state NOT IN ('idle', 'idle in transaction (aborted)') AND query NOT ILIKE '%pg_stat_activity%' ORDER BY query_start\"" || echo '(ssh сбой — снапшот пропущен)'
        i=$((i+1))
        if [ "$i" -lt "{{shots}}" ]; then sleep 2; fi
    done
