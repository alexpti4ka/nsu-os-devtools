# TShark выводит заголовок и строки пакетов, разделённые табуляцией.
BEGIN {
    FS = "\t"
    client = "172.28.80.10"
    router = "172.28.80.2"
    web = "172.28.81.20"
    host = "b-" ticket ".catalog.lab.test"
}
NR == 1 {
    for (i = 1; i <= NF; i++) column[$i] = i
    next
}
function field(name) { return $(column[name]) }
function flag(name) { return field(name) == "1" || field(name) == "True" }
function fail(message) { print message > "/dev/stderr"; exit 1 }
{
    src = field("ip.src")
    dst = field("ip.dst")
    name = field("dns.qry.name")
    id = field("dns.id")
    if (src == client && dst == router && field("udp.dstport") == 53 && !flag("dns.flags.response"))
        queries[name, id, field("udp.srcport")] = 1
    if (src == router && dst == client && field("udp.srcport") == 53 && flag("dns.flags.response") &&
        ((name, id, field("udp.dstport")) in queries)) {
        if (name == host && field("dns.flags.rcode") == "0" && field("dns.a") == web) dns_ok = 1
        if (name == "book.lab.test" && field("dns.flags.rcode") == "3") nxdomain = 1
    }

    stream = field("tcp.stream")
    if (stream == "") next
    if (src == client && dst == web) {
        if (field("tcp.dstport") == 8080 && flag("tcp.flags.syn")) refused[stream] = 1
        if (field("tcp.dstport") != 8000) next
        if (field("http.request.uri") == "/absent") absent[stream] = 1
        if (field("tcp.srcport") != port || field("eth.dst") != mac) next
        if (dns_ok && flag("tcp.flags.syn") && !flag("tcp.flags.ack")) syn[stream] = field("tcp.seq_raw")
        if ((stream in synack) && !flag("tcp.flags.syn") && flag("tcp.flags.ack")) ack[stream] = 1
        if (field("http.request.method") == "GET" && field("http.host") == (host ":8000") &&
            field("http.request.uri") == ("/tickets/" ticket) && (stream in ack)) request[stream] = 1
    }
    if (src == web && dst == client) {
        if ((stream in refused) && field("tcp.srcport") == 8080 && flag("tcp.flags.reset")) reset_ok = 1
        if ((stream in absent) && field("http.response.code") == 404) missing_ok = 1
        if ((stream in syn) && flag("tcp.flags.syn") && flag("tcp.flags.ack")) synack[stream] = field("tcp.seq_raw")
        if (stream in request) {
            if (field("http.response.code") == 200) ok[stream] = 1
            payload[stream] = payload[stream] field("tcp.payload")
        }
    }
}
END {
    if (!dns_ok) fail("В записи нет DNS-запроса и ответа для вашего билета.")
    if (!length(request)) fail("Проверьте MAC шлюза и порт клиента. Запись должна включать рукопожатие TCP и персональный GET.")
    if (!nxdomain || !reset_ok || !missing_ok) fail("В записи нужны все три сбоя из задачи 4: ошибка DNS, отказ на порту 8080 и HTTP 404.")
    for (stream in request)
        if ((stream in ok) && index(payload[stream], receipt_hex)) {
            print syn[stream] ":" synack[stream]
            exit
        }
    fail("В ответе HTTP 200 не найден введённый код билета.")
}
