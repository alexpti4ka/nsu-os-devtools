#!/usr/bin/env bash
set -euo pipefail
umask 077

root=$(cd -- "$(dirname -- "$0")" && pwd)
results="$root/s8-results"
image=s8-networks-client:v2
max_capture=$((2 * 1024 * 1024))
members=(s8-results/card.json s8-results/answers.json s8-results/traffic.pcap)
case ${1:-pack} in
    prepare|pack)
        mkdir -p "$results"
        # Один каталог сдачи может быть открыт в двух терминалах.
        exec {results_fd}<"$results"
        flock "$results_fd"
        work=$(mktemp -d "$results/.submission-XXXXXXXX")
        ;;
    *) work=$(mktemp -d) ;;
esac
trap 'rm -rf -- "$work"' EXIT

die() { echo "$*" >&2; exit 1; }
step_failed() {
    local status=$1 action=$2 hint=$3
    if ((status == 124)); then
        die "$action: истекло время ожидания. $hint"
    fi
    die "$action: ошибка (код $status). $hint"
}
usage() {
    echo 'Запуск: ./check.sh prepare | ./check.sh | ./check.sh verify АРХИВ... [--student Фамилия]'
}
ensure_image() {
    if ! docker image inspect "$image" >/dev/null 2>&1; then
        docker build -q -t "$image" "$root" >&2
    fi
}
# jq и TShark уже входят в образ стенда. Для проверки сеть ему не нужна.
in_image() {
    local tool=$1
    shift
    timeout 90s docker run --rm -i --network none --read-only --cap-drop ALL --user 65534:65534 \
        --memory 256m --entrypoint "$tool" "$image" "$@"
}
random_hex() { od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'; }
hex() { od -An -v -tx1 | tr -d ' \n'; }

read_card() {
    # Старые архивы сохраняют прежнюю формулу билета для повторной проверки.
    local row identity
    row=$(in_image jq -ser '
        def clean: type == "string" and length > 0 and length <= 100 and (test("[[:cntrl:]]") | not);
        def surname: clean and test("^\\p{L}[\\p{L}\\p{M}’\u0027-]*( [\\p{L}\\p{M}’\u0027-]+)*$");
        select(length == 1) | .[0] |
        select(.nonce | type == "string" and test("^[0-9a-f]{32}$")) |
        if keys == ["nonce","surname"] and (.surname | surname) then ["new", .surname, .nonce]
        elif keys == ["group","nonce","student"] and (.student | clean) and (.group | clean)
        then ["old", .student, .nonce, .group]
        else error("Некорректная фамилия или карточка") end | @tsv
    ' < "$1") || step_failed "$?" 'Проверка карточки' 'Проверьте состояние Docker и фамилию в карточке.'
    IFS=$'\t' read -r version student nonce old_group <<< "$row"
    identity=$student
    if [[ $version == old ]]; then
        identity+=$'\n'$old_group
        student=${student%% *}
    fi
    tag=$(printf '%s\n%s' "$identity" "$nonce" | sha256sum | cut -c1-20)
    number=$((16#${tag:0:4} % 3 + 1))
}

prepare() {
    local card="$results/card.json"
    if [[ -f $card ]]; then
        echo 'Проверяю сохранённую карточку…' >&2
        read_card "$card"
    else
        version=new_card
    fi
    if [[ $version != new ]]; then
        read -r -p 'Фамилия: ' student
        echo 'Создаю карточку в Docker…' >&2
        # jq -n получает данные через аргументы и не должен читать терминал.
        in_image jq -n --arg s "$student" --arg n "$(random_hex 16)" \
            '{surname:$s, nonce:$n}' < /dev/null > "$work/card.json" \
            || step_failed "$?" 'Создание карточки' 'Проверьте состояние Docker.'
        echo 'Проверяю карточку…' >&2
        read_card "$work/card.json"
        mv -- "$work/card.json" "$card"
    fi
    echo 'Создаю страницу билета в контейнере web…' >&2
    (cd "$root" && timeout 30s docker compose exec -T web sh -ec '
        cd /srv/www; mkdir -p tickets
        if [ ! -s "tickets/$1" ]; then printf "Ticket %s: %s\n" "$1" "$2" > "tickets/$1"; fi
    ' sh "$tag" "$(random_hex 8)" < /dev/null) \
        || step_failed "$?" 'Создание страницы билета' 'Запустите docker compose ps и проверьте, что служба web в состоянии Up.'
    printf 'http://b-%s.catalog.lab.test:8000/tickets/%s\n' "$tag" "$tag" > "$results/url.txt"
    echo "$student. Билет $tag. Адрес сохранён в s8-results/url.txt."
}

check_capture() {
    local pcap=$1 mac=$2 port=$3 receipt=$4 diagnosis=$5 size receipt_hex
    local diagnoses=(DNS TCP HTTP)
    [[ $diagnosis == "${diagnoses[number-1]}" ]] || die "Проверьте диагноз для адреса №$number."
    [[ $mac =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ && $port =~ ^[0-9]{1,5}$ ]] || die 'Проверьте формат MAC и порта.'
    [[ $receipt =~ ^[a-f0-9]{16}$ ]] || die 'Код после двоеточия должен содержать 16 шестнадцатеричных цифр.'
    size=$(wc -c < "$pcap")
    ((size > 24 && size <= max_capture)) || die 'Запись пуста или превышает 2 МиБ.'
    receipt_hex=$(printf 'Ticket %s: %s\n' "$tag" "$receipt" | hex)
    local fields=(eth.dst ip.src ip.dst udp.srcport udp.dstport dns.id dns.qry.name dns.flags.response
        dns.flags.rcode dns.a tcp.stream tcp.srcport tcp.dstport tcp.seq_raw tcp.flags.syn tcp.flags.ack
        tcp.flags.reset http.request.method http.host http.request.uri http.response.code tcp.payload)
    local opts=() f
    for f in "${fields[@]}"; do opts+=(-e "$f"); done
    in_image tshark -n -r - -d tcp.port==8000,http -T fields -E header=y -E occurrence=f "${opts[@]}" < "$pcap" |
        awk -v ticket="$tag" -v mac="$mac" -v port="$port" -v receipt_hex="$receipt_hex" -f "$root/capture.awk"
}

pack() {
    [[ -s $results/card.json ]] || die 'Сначала выполните ./check.sh prepare.'
    mkdir "$work/s8-results"
    cp -- "$results/card.json" "$work/s8-results/card.json"
    read_card "$work/s8-results/card.json"
    [[ $version == new ]] || die 'Обновите билет командой ./check.sh prepare и повторите задачи 3 и 4.'
    [[ -f $results/traffic.pcap ]] || die 'Скопируйте traffic.pcap по инструкции в разделе сдачи.'
    local mac port receipt diagnosis archive
    read -r -p 'MAC шлюза из задачи 1: ' mac
    read -r -p 'Порт клиента при запросе билета: ' port
    read -r -p 'Код после двоеточия в строке Ticket: ' receipt
    read -r -p "Адрес №$number в задаче 4. Где сбой (DNS/TCP/HTTP)? " diagnosis
    head -c "$((max_capture+1))" "$results/traffic.pcap" > "$work/s8-results/traffic.pcap"
    check_capture "$work/s8-results/traffic.pcap" "${mac,,}" "$port" "${receipt,,}" "${diagnosis^^}" >/dev/null
    in_image jq -n --arg m "${mac,,}" --arg p "$port" --arg r "${receipt,,}" --arg d "${diagnosis^^}" \
        '{gateway_mac:$m, client_port:$p, receipt:$r, diagnosis:$d}' < /dev/null > "$work/s8-results/answers.json"
    archive="s8-networks-$student-$tag.tar.gz"
    tar -C "$work" -czf "$work/archive.tar.gz" "${members[@]}"
    mv -- "$work/s8-results/answers.json" "$results/answers.json"
    mv -- "$work/archive.tar.gz" "$root/$archive"
    echo "Проверка пройдена. Сдайте файл $archive"
}

verify_one() {
    local archive=$1 expected=$2 tarfile="$work/archive.tar" limit=$((max_capture + 32768))
    gzip -dc -- "$archive" | head -c "$((limit+1))" > "$tarfile"
    (( $(wc -c < "$tarfile") <= limit )) || die 'Слишком большой архив.'
    # Из архива читаем только три обычных файла через stdout, без распаковки путей.
    tar -tf "$tarfile" | LC_ALL=C sort > "$work/members"
    printf '%s\n' "${members[@]}" | LC_ALL=C sort | cmp -s - "$work/members" || die 'Неверный состав архива.'
    tar -tvf "$tarfile" | awk 'substr($0,1,1)!="-" {exit 1}' || die 'В архиве ожидаются обычные файлы.'
    local file
    for file in "${members[@]}"; do tar -xOf "$tarfile" -- "$file" > "$work/${file##*/}"; done
    read_card "$work/card.json"
    [[ -z $expected || $student == "$expected" ]] || die 'Архив оформлен на другую фамилию.'
    local answers mac port receipt diagnosis
    answers=$(in_image jq -ser 'select(length==1) | .[0] |
        select(keys == ["client_port","diagnosis","gateway_mac","receipt"]) |
        [.gateway_mac,.client_port,.receipt,.diagnosis] | select(all(.[]; type=="string")) | @tsv' < "$work/answers.json")
    IFS=$'\t' read -r mac port receipt diagnosis <<< "$answers"
    check_capture "$work/traffic.pcap" "$mac" "$port" "$receipt" "$diagnosis"
    echo "Проверено: $student, билет $tag. Ответы и три сбоя подтверждены." >&2
}

verify_batch() {
    local archives=() expected='' failed=0 archive flow
    declare -A seen=()
    while (($#)); do
        case $1 in
            --student) (($# >= 2)) || die 'Укажите фамилию после --student.'; expected=$2; shift 2 ;;
            -*) die "Неизвестный параметр $1" ;;
            *) archives+=("$1"); shift ;;
        esac
    done
    ((${#archives[@]})) || die 'Укажите хотя бы один архив.'
    for archive in "${archives[@]}"; do
        if flow=$("$root/check.sh" --read-archive "$archive" "$expected"); then
            if [[ -n ${seen[$flow]+yes} ]]; then
                echo "Повтор TCP-сеанса: ${seen[$flow]} и $archive" >&2
                failed=1
            else
                seen[$flow]=$archive
            fi
        else
            echo "Проверка не пройдена: $archive" >&2
            failed=1
        fi
    done
    return "$failed"
}

case ${1:-pack} in
    --help|-h) usage ;;
    prepare) ensure_image; prepare ;;
    pack) ensure_image; pack ;;
    verify) shift; ensure_image; verify_batch "$@" ;;
    --read-archive) verify_one "$2" "$3" ;;
    *) usage >&2; exit 1 ;;
esac
