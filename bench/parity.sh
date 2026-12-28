#!/bin/sh
# Sends identical requests to Kong and the Blood gateway and compares status + body.
fail=0
# from <service> curl-args...: run curl inside a container, so the client address is known.
from() { s=$1; shift; docker compose exec -T "$s" curl -sk -m5 "$@"; }
norm() { tr -d '\n' | sed -E 's/"rid":"[^"]*"/"rid":"*"/; s/,[[:space:]]*"request_id":"[^"]*"//; s/":[[:space:]]+/":/g; s/\{[[:space:]]+/{/; s/[[:space:]]+\}/}/'; }
# check label client scheme path curl-args...
check() {
    label=$1 client=$2 scheme=$3 path=$4; shift 4
    port=8000; [ "$scheme" = https ] && port=8443
    k=$(from "$client" -w ' %{http_code}' "$@" "$scheme://kong:$port$path" | norm)
    b=$(from "$client" -w ' %{http_code}' "$@" "$scheme://blood:$port$path" | norm)
    b2=$(echo "$b" | sed 's/blood:/kong:/g; s/"xfh":"blood"/"xfh":"kong"/')
    if [ -n "$b" ] && [ "$k" = "$b2" ]; then echo "ok    $label"
    else echo "DIFF  $label"; echo "  kong : $k"; echo "  blood: $b"; fail=1; fi
}
key='apikey: secret-key'
for s in http https; do
    check "$s plain proxy"        load $s '/plain/a/b?x=1'
    check "$s POST with body"     load $s /plain -X POST -d hello
    check "$s no route"           load $s /nope
    check "$s key missing"        load $s /auth
    check "$s key wrong"          load $s /auth -H 'apikey: no'
    check "$s key ok"             load $s /auth -H "$key"
    check "$s key in query"       load $s '/auth?apikey=secret-key'
    check "$s all plugins"        load $s /full -H "$key"
    check "$s terminated"         load $s /blocked
    check "$s forged X-Forwarded" load $s /plain -H 'X-Forwarded-For: 1.2.3.4' -H 'X-Real-IP: 9.9.9.9' -H 'X-Forwarded-Proto: gopher'
    check "$s allow: listed ip"   load $s /only-load
    check "$s allow: other ip"    upstream $s /only-load
    check "$s deny: listed ip"    load $s /not-load
    check "$s deny: other ip"     upstream $s /not-load
    check "$s deny: subnet"       load $s /not-net
done
for i in 1 2; do
    for gw in kong blood; do eval "$gw=\$(from load http://$gw:8000/balanced | grep -o '\"host\":\"[^\"]*\"' | sed 's/900[01]/900N/')"; done
    if [ "$kong" = "$blood" ]; then echo "ok    balanced Host header $i"; else echo "DIFF  balanced Host header: $kong vs $blood"; fail=1; fi
done
check "forged consumer"           load http /plain -H 'X-Consumer-Username: admin'
for i in 1 2 3; do check "per-consumer limit call $i" load http /limited; done
for i in 1 2 3; do check "per-ip limit, ip A call $i" load http /per-ip; done
check "per-ip limit, ip B has its own window" upstream http /per-ip
for gw in kong blood; do
    echo "--- $gw: weighted balancing (want 300/400 and 100/400)"
    from load "http://$gw:8000/balanced?[1-400]" | grep -o '"backend":"[0-9]*"' | sort | uniq -c
    echo "--- $gw: negotiated TLS"
    docker compose exec -T load sh -c "curl -skv -o /dev/null https://$gw:8443/plain 2>&1 | grep 'SSL connection using'"
    echo "--- $gw: response headers"
    from load -D - -o /dev/null -H "$key" -H 'X-Request-ID: abc' http://$gw:8000/full | grep -iE '^(x-request-id|x-added|x-ratelimit|ratelimit)' | tr -d '\r' | sed -E 's/(Reset): [0-9]+/\1: N/I' | sort -f
done
echo "--- gaps"
# Request ids, window reset seconds and Kong's JSON layout differ by nature.
for n in 1 2; do check "path traversal $n"  load http /plain/../auth --path-as-is; done
check "encoded dot segments"      load http /plain/%2e%2e/auth --path-as-is
check "encoded letters in path"   load http /%61uth --path-as-is
check "double slashes"            load http //auth --path-as-is
check "traversal with key"        load http /plain/../auth/x/./y/.. --path-as-is -H "$key"
check "encoded slash is kept"     load http /plain/a%2fb%20c --path-as-is
check "hide_credentials header"   load http /hide -H "$key"
check "hide_credentials query"    load http '/hide?a=1&apikey=secret-key&b=2'
check "consumer custom id"        load http /auth -H "$key"
check "duplicate api key"         load http '/auth?apikey=a&apikey=b'
check "encoded key in query"      load http '/auth?apikey=secret%2Dkey'
check "preflight skips auth"      load http /preflight -X OPTIONS
check "preflight route, GET"      load http /preflight
check "https-only over http"      load http /secure
check "https-only over https"     load https /secure
check "http-only over https"      load https /insecure
check "http-only over http"       load http /insecure
check "disabled plugin"           load http /off
check "disabled service"          load http /switched-off
check "limit_by ip, 1st"          load http /by-ip -H "$key"
check "custom limit error"        load http /by-ip -H "$key"
check "terminate default 503"     load http /term503
check "terminate default 401"     load http /term401
check "priority: broad"           load http /pri/x -X POST
check "priority: method + path"   load http /pri/x
check "priority: longer path"     load http /pri/sub/x -X POST
check "host route"                load http /anything -H 'Host: special.test'
check "host route with port"      load http /anything -H 'Host: SPECIAL.test:8000'
check "no match by method"        load http /nothing -X DELETE
check "service base path"         load http /based/x
check "unstripped, preserve_host" load http /kept/x -H 'Host: me.test'
check "connection refused"        load http /refused
check "connect timeout"           load http /timeout
for i in 1 2 3 4; do check "dead target in pool, call $i" load http /half-dead; done

# compare label scheme path [curl-args...]: status line plus the headers plugins own.
headers() {
    s=$1; shift; path=$1; shift
    port=8000; [ "$s" = https ] && port=8443
    from load -D - -o /dev/null "$@" "$s://$gw:$port$path" | tr -d '\r' | tr 'A-Z' 'a-z' \
      | grep -E '^(http/|x-request-id|x-added|x-new|x-ratelimit|ratelimit|retry-after|www-authenticate|upgrade|location|content-type)' \
      | sed -E 's/^(ratelimit-reset|retry-after): [0-9]+/\1: N/; s/^(http\/[0-9.]+ [0-9]+).*/\1/; s/^(x-request-id): .*/\1: ID/' | sort
}
compare() {
    label=$1; shift
    gw=kong; k=$(headers "$@"); gw=blood; b=$(headers "$@")
    if [ -n "$b" ] && [ "$k" = "$b" ]; then echo "ok    headers: $label"
    else echo "DIFF  headers: $label"; echo "$k" > /tmp/kb-k; echo "$b" > /tmp/kb-b; diff /tmp/kb-k /tmp/kb-b; fail=1; fi
}
for i in 1 2 3 4; do compare "five windows, call $i" http /multi; done
compare "limit_by ip, blocked"     http /by-ip -H "$key"
compare "hidden limit headers"     http /quiet
compare "401 with plugins"         http /rejected
compare "add only if absent"       http /overwrite
compare "426 upgrade"              http /secure
compare "301 redirect"             http '/secure301/x?q=1' -H 'Host: me.test'
compare "401 authenticate"         http /auth
compare "404"                      http /nothing -X DELETE
compare "HEAD"                     http /plain -I
compare "refused"                  http /refused

# Sizes.
dd if=/dev/zero of=data/post bs=1048576 count=3 2>/dev/null
docker compose cp data/post load:/tmp/post >/dev/null 2>&1
for gw in kong blood; do
    eval "up_$gw=\$(from load -o /dev/null -w '%{http_code}' --data-binary @/tmp/post http://$gw:8000/plain)"
    eval "down_$gw=\$(from load -o /dev/null -w '%{http_code}:%{size_download}' http://$gw:8000/plain/big)"
done
for t in up down; do
    eval "k=\$${t}_kong b=\$${t}_blood"
    if [ "$k" = "$b" ]; then echo "ok    large body $t: $b"; else echo "DIFF  large body $t: kong=$k blood=$b"; fail=1; fi
done
exit $fail
