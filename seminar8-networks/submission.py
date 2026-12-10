"""Именная сдача семинара 8. Запуск через ./check.sh."""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent
RESULTS = ROOT / "s8-results"
IMAGE = "s8-networks-client:local"
MAX_CAPTURE = 2 * 1024 * 1024
CLIENT, ROUTER, WEB = "172.28.80.10", "172.28.80.2", "172.28.81.20"
FILES = {"card.json", "answers.json", "traffic.pcap"}
ERRORS = (ValueError, OSError, EOFError, subprocess.SubprocessError, tarfile.TarError)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def encode(data):
    return (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode()


def validate_card(card):
    require(isinstance(card, dict) and set(card) == {"student", "group", "nonce"},
            "Повреждена именная карточка.")
    for key in ("student", "group"):
        value = card[key]
        require(isinstance(value, str) and 1 <= len(value) <= 100
                and all(c.isalnum() or c in " ._’-'" for c in value) and value[0].isalnum(),
                "В имени или группе недопустимые символы.")
    require(len(card["student"].split()) >= 2, "Введите фамилию и имя через пробел.")
    require(isinstance(card["nonce"], str) and re.fullmatch("[0-9a-f]{32}", card["nonce"]),
            "Неверный номер запуска.")


def ticket(card):
    validate_card(card)
    parts = [card["student"], card["group"], card["nonce"]]
    return hashlib.sha256("\n".join(parts).encode()).hexdigest()[:20]


def host(tag):
    return f"b-{tag}.catalog.lab.test"


def case_number(tag):
    return int(tag[:4], 16) % 3 + 1


def prepare():
    RESULTS.mkdir(exist_ok=True)
    path = RESULTS / "card.json"
    if path.exists():
        card = json.loads(path.read_bytes())
    else:
        card = {"student": input("Фамилия и имя: ").strip(),
                "group": input("Группа: ").strip(), "nonce": secrets.token_hex(16)}
        validate_card(card)
        with path.open("xb") as file:
            file.write(encode(card))
    tag = ticket(card)
    # Повторный запуск сохраняет тот же билет, пока существует контейнер.
    subprocess.run(["docker", "compose", "exec", "-T", "web", "sh", "-ec",
                    'cd /srv/www; mkdir -p tickets; if [ ! -s "tickets/$1" ]; then '
                    'printf "Ticket %s: %s\\n" "$1" "$2" > "tickets/$1"; fi',
                    "sh", tag, secrets.token_hex(8)], cwd=ROOT, check=True)
    (RESULTS / "url.txt").write_text(f"http://{host(tag)}:8000/tickets/{tag}\n")
    print(f'{card["student"]}, {card["group"]}. Билет {tag}. Адрес в s8-results/url.txt.')


# Поля читаются из бинарного захвата независимо от введённых ответов.
FIELDS = ("frame.number eth.dst ip.src ip.dst udp.srcport udp.dstport dns.id dns.qry.name "
          "dns.flags.response dns.flags.rcode dns.a tcp.stream tcp.srcport tcp.dstport "
          "tcp.seq_raw tcp.flags.syn tcp.flags.ack tcp.flags.reset http.request.method http.host "
          "http.request.uri http.response.code tcp.payload").split()


def packets(data):
    require(24 < len(data) <= MAX_CAPTURE, "Захват пуст или больше 2 МиБ. Повторите задачи 3 и 4.")
    if subprocess.run(["docker", "image", "inspect", IMAGE], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode:
        subprocess.run(["docker", "build", "-q", "-t", IMAGE, "."], cwd=ROOT, check=True)
    command = ["docker", "run", "--rm", "-i", "--network", "none", "--cap-drop", "ALL",
               "--user", "65534:65534", "--read-only", "--memory", "256m",
               "--entrypoint", "tshark", IMAGE, "-n", "-r", "-", "-d", "tcp.port==8000,http",
               "-T", "fields", "-E", "occurrence=f"]
    for field in FIELDS:
        command.extend(["-e", field])
    result = subprocess.run(command, input=data, stdout=subprocess.PIPE, check=True, timeout=90)
    bool_fields = {"True": "1", "False": "0"}
    rows = []
    for line in result.stdout.decode().splitlines():
        # Версии TShark выводят булевы поля как True/False или 1/0.
        values = [bool_fields.get(v, v) for v in line.split("\t")]
        require(len(values) == len(FIELDS), "Некорректная запись пакета.")
        rows.append(dict(zip(FIELDS, values)))
    return rows


def matches(rows, **fields):
    return [p for p in rows if all(p[k] == v for k, v in fields.items())]


def dns_exchange(rows, name, rcode):
    queries = matches(rows, **{"ip.src": CLIENT, "ip.dst": ROUTER, "udp.dstport": "53",
                               "dns.qry.name": name, "dns.flags.response": "0"})
    for query in queries:
        replies = matches(rows, **{"ip.src": ROUTER, "ip.dst": CLIENT, "udp.srcport": "53",
                                   "udp.dstport": query["udp.srcport"], "dns.id": query["dns.id"],
                                   "dns.qry.name": name, "dns.flags.response": "1",
                                   "dns.flags.rcode": rcode})
        for reply in replies:
            if int(query["frame.number"]) < int(reply["frame.number"]) and (rcode != "0" or reply["dns.a"] == WEB):
                return int(reply["frame.number"])
    raise ValueError(f"В захвате нет ожидаемого DNS-обмена для {name}.")


def validate(card, answers, capture):
    tag = ticket(card)
    require(isinstance(answers, dict) and set(answers) == {"gateway_mac", "client_port", "receipt", "diagnosis"}
            and all(isinstance(v, str) for v in answers.values()), "Повреждён файл ответов.")
    rows = packets(capture)
    dns_frame = dns_exchange(rows, host(tag), "0")
    requests = matches(rows, **{"ip.src": CLIENT, "ip.dst": WEB, "tcp.dstport": "8000",
                                "http.request.method": "GET", "http.host": host(tag) + ":8000",
                                "http.request.uri": "/tickets/" + tag})
    require(requests, "В записи нет GET по адресу из s8-results/url.txt.")
    attempts = matches(requests, **{"tcp.srcport": answers["client_port"], "eth.dst": answers["gateway_mac"]})
    require(attempts, "Проверьте MAC шлюза и порт клиента по персональному GET.")
    flow = matches(rows, **{"tcp.stream": attempts[0]["tcp.stream"]})
    outbound = matches(flow, **{"ip.src": CLIENT, "ip.dst": WEB})
    inbound = matches(flow, **{"ip.src": WEB, "ip.dst": CLIENT})
    syn = matches(outbound, **{"tcp.flags.syn": "1", "tcp.flags.ack": "0"})
    synack = matches(inbound, **{"tcp.flags.syn": "1", "tcp.flags.ack": "1"})
    ack = matches(outbound, **{"tcp.flags.syn": "0", "tcp.flags.ack": "1"})
    require(syn and synack and ack and dns_frame < int(syn[0]["frame.number"])
            < int(synack[0]["frame.number"]) < int(ack[0]["frame.number"]) <= int(attempts[0]["frame.number"]),
            "Не видно начала соединения. Начните захват до запроса.")
    require(matches(inbound, **{"http.response.code": "200"}), "Нет HTTP 200 в соединении с билетом.")
    body = b"".join(bytes.fromhex(p["tcp.payload"]) for p in inbound)
    receipt = answers["receipt"]
    require(re.fullmatch("[a-f0-9]{16}", receipt) and f"Ticket {tag}: {receipt}\n".encode() in body,
            "Сверьте код в ответе сервера со строкой Ticket.")

    dns_exchange(rows, "book.lab.test", "3")
    refused = matches(rows, **{"ip.src": CLIENT, "ip.dst": WEB, "tcp.dstport": "8080", "tcp.flags.syn": "1"})
    resets = matches(rows, **{"ip.src": WEB, "ip.dst": CLIENT, "tcp.srcport": "8080", "tcp.flags.reset": "1"})
    require({p["tcp.stream"] for p in refused} & {p["tcp.stream"] for p in resets},
            "Нет попытки подключения и отказа на порту 8080. Повторите задачу 4 в захвате.")
    absent = matches(rows, **{"ip.src": CLIENT, "ip.dst": WEB, "http.request.uri": "/absent"})
    missing = matches(rows, **{"ip.src": WEB, "ip.dst": CLIENT, "http.response.code": "404"})
    require({p["tcp.stream"] for p in absent} & {p["tcp.stream"] for p in missing},
            "Нет запроса /absent с ответом 404. Повторите задачу 4 в захвате.")
    require(answers["diagnosis"] == ("DNS", "TCP", "HTTP")[case_number(tag) - 1],
            f"Проверьте диагноз для адреса №{case_number(tag)} в задаче 4.")
    # Начальные номера TCP выбирают обе ОС независимо для каждого соединения.
    flow_id = (syn[0]["tcp.seq_raw"], synack[0]["tcp.seq_raw"])
    print(f'Проверено: {card["student"]}, группа {card["group"]}, билет {tag}.')
    print(f'Шлюз {answers["gateway_mac"]}, порт клиента {answers["client_port"]}. '
          f'Билет получен, три сбоя подтверждены, диагноз №{case_number(tag)} верен.')
    return flow_id


def pack():
    card = json.loads((RESULTS / "card.json").read_bytes())
    tag = ticket(card)
    with (RESULTS / "traffic.pcap").open("rb") as file:
        capture = file.read(MAX_CAPTURE + 1)
    answers = {"gateway_mac": input("MAC шлюза из задачи 1: ").strip().lower(),
               "client_port": input("Порт клиента при запросе билета: ").strip(),
               "receipt": input("Код после двоеточия в строке Ticket: ").strip().lower(),
               "diagnosis": input(f"Адрес №{case_number(tag)} в задаче 4. Где сбой (DNS/TCP/HTTP)? ").strip().upper()}
    validate(card, answers, capture)
    name = f's8-networks-{card["student"].split()[0]}-{tag}.tar.gz'
    (RESULTS / "answers.json").write_bytes(encode(answers))
    with tempfile.TemporaryDirectory(dir=ROOT) as directory:
        temp = Path(directory) / name
        with tarfile.open(temp, mode="w:gz") as archive:
            for filename, data in [("card.json", encode(card)), ("answers.json", encode(answers)), ("traffic.pcap", capture)]:
                info = tarfile.TarInfo("s8-results/" + filename)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
        temp.replace(ROOT / name)
    print("Сдайте файл", name)


def verify(path, student, group):
    limit = MAX_CAPTURE + 32 * 1024
    with gzip.open(path, "rb") as zipped:
        raw = zipped.read(limit + 1)
    require(len(raw) <= limit, "Слишком большой архив.")
    data = {}
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as archive:
        for entry in archive:
            name = entry.name.removeprefix("s8-results/")
            require(entry.name == "s8-results/" + name and name in FILES and name not in data
                    and entry.isreg() and 0 < entry.size <= (MAX_CAPTURE if name == "traffic.pcap" else 4096),
                    "Неожиданный файл в архиве.")
            data[name] = archive.extractfile(entry).read()
    require(data.keys() == FILES, "В архиве отсутствуют обязательные файлы.")
    card = json.loads(data["card.json"])
    validate_card(card)
    require(not student or student == card["student"], "Архив оформлен на другого студента.")
    require(not group or group == card["group"], "Группа не совпадает.")
    return validate(card, json.loads(data["answers.json"]), data["traffic.pcap"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode")
    modes.add_parser("prepare", help="создать именной билет на работающем стенде")
    reader = modes.add_parser("verify", help="проверить готовый архив")
    reader.add_argument("archives", type=Path, nargs="+")
    reader.add_argument("--student")
    reader.add_argument("--group")
    args = parser.parse_args()
    if args.mode == "prepare":
        prepare()
    elif args.mode == "verify":
        seen = {}
        failed = False
        for path in args.archives:
            try:
                flow_id = verify(path, args.student, args.group)
                require(flow_id not in seen, f"Повтор TCP-сеанса из {seen.get(flow_id)}.")
                seen[flow_id] = path
            except ERRORS as exc:
                print(f"{path}: {exc}", file=sys.stderr)
                failed = True
        if failed:
            sys.exit(1)
    else:
        pack()



if __name__ == "__main__":
    try:
        main()
    except ERRORS as exc:
        sys.exit(f"Проверка не завершена. {exc}")
