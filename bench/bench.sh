#!/bin/sh
# Kong vs Blood (4 workers each), plus the upstream alone as a ceiling for the plain scenario.
# No CPU pinning: this Docker runtime ignores it. Usage: ./bench.sh > results.csv
DUR=${DUR:-15s}
run() { docker compose exec -T load wrk -t6 -c"$1" -d"$2" --latency -H 'apikey: secret-key' -H "$3" "$4"; }
ms() { echo "$1" | awk '{v=$1+0; if ($1 ~ /us$/) v/=1000; else if ($1 !~ /ms$/) v*=1000; printf "%.2f", v}'; }
echo "round,scenario,conns,target,rps,p50_ms,p99_ms,bad,mem_mib,cpu_pct"
for round in ${ROUNDS:-1 2 3}; do
  for scenario in plain auth full balanced tls tls-full handshake; do
    for conns in 64 512; do
      [ "$scenario$conns" = handshake512 ] && continue
      for name in kong blood upstream; do
        base="http://$name:8000"; path=/$scenario; header='X-Bench: 1'
        case $scenario in
          tls) base="https://$name:8443"; path=/plain ;;
          tls-full) base="https://$name:8443"; path=/full ;;
          # A new TCP and TLS handshake for every request.
          handshake) base="https://$name:8443"; path=/plain; header='Connection: close' ;;
        esac
        if [ $name = upstream ]; then [ $scenario = plain ] || continue; base=http://upstream:9000; fi
        run "$conns" 3s "$header" "$base$path" >/dev/null
        stats=/tmp/kb-stats.$$
        ( sleep 7; docker stats --no-stream --format '{{.MemUsage}} {{.CPUPerc}}' "kongblood-$name-1" > $stats ) &
        out=$(run "$conns" "$DUR" "$header" "$base$path"); wait
        rps=$(echo "$out" | awk '/^Requests\/sec/{print $2}')
        p50=$(ms "$(echo "$out" | awk '$1=="50%"{print $2}')")
        p99=$(ms "$(echo "$out" | awk '$1=="99%"{print $2}')")
        bad=$(echo "$out" | awk '/Non-2xx|Socket errors/{sub(/^ +/, ""); printf "%s;", $0}' | tr ',' ' ')
        mem=$(awk '{v=$1+0; if ($1 ~ /GiB/) v*=1024; printf "%.0f", v}' $stats); cpu=$(awk '{print $NF+0}' $stats); rm -f $stats
        echo "$round,$scenario,$conns,$name,$rps,$p50,$p99,$bad,$mem,$cpu"
      done
    done
  done
done
