#!/usr/bin/env bash
# Print test pages with a container image of the Gutenprint Printer Application.
#
# Usage: test-container.sh <image>
#
# The pages go to a simulated network printer on this computer. Set
# CONTAINER_ENGINE=podman to use Podman instead of Docker, and PORT or
# PRINTER_PORT if the ports 8000 or 9100 are in use.
set -euo pipefail

image=${1:?Usage: $0 <image>}
engine=${CONTAINER_ENGINE:-docker}
port=${PORT:-8000}
printer_port=${PRINTER_PORT:-9100}
testpage=/usr/share/gutenprint-printer-app/testpage.pdf
jobs=$(mktemp -d)
container=
printer=

fail() {
    echo "FAILED: $*" >&2
    exit 1
}

cleanup() {
    local status=$?
    if [ -n "$container" ]; then
        if [ "$status" -ne 0 ]; then
            "$engine" logs "$container" 2>&1 | tail -n 50 >&2 || true
        fi
        "$engine" rm -f "$container" > /dev/null || true
    fi
    [ -z "$printer" ] || kill "$printer" 2> /dev/null || true
    rm -rf "$jobs"
}
trap cleanup EXIT

app() {
    "$engine" exec "$container" gutenprint-printer-app "$@"
}

wait_for_server() {
    for _ in $(seq 60); do
        if curl -fsS -o /dev/null "http://localhost:$port/" 2> /dev/null; then
            return
        fi
        sleep 1
    done
    fail "the server did not start"
}

if (exec 3<> "/dev/tcp/localhost/$port") 2> /dev/null; then
    fail "port $port is in use, set PORT to another one"
fi

# Simulated printer: saves each job as <number>.prn
python3 -c '
import itertools, os, socket, sys
server = socket.create_server(("127.0.0.1", int(sys.argv[1])))
for number in itertools.count(1):
    connection, _ = server.accept()
    name = f"{sys.argv[2]}/{number}"
    with connection, open(name, "wb") as job:
        while data := connection.recv(65536):
            job.write(data)
    os.rename(name, name + ".prn")
' "$printer_port" "$jobs" &
printer=$!

container=$("$engine" run -d --network host --cap-drop=ALL "$image" \
    -o server-hostname=localhost -o server-port="$port" -o log-file=- server)
wait_for_server

echo "Checking the driver list"
drivers=$(app drivers)
count=$(wc -l <<< "$drivers")
echo "$count drivers"
[ "$count" -gt 3000 ] || fail "drivers are missing"

# print_page <job number> <queue> <driver> <start of the output in hex>
print_page() {
    local number=$1 queue=$2 driver=$3 expected=$4 size start

    echo "Printing with $driver"
    app add -d "$queue" -v "cups:socket://localhost:$printer_port" -m "$driver" ||
        fail "could not add a queue with $driver"
    app submit -d "$queue" "$testpage" > /dev/null ||
        fail "could not submit a job to $queue"
    for _ in $(seq 120); do
        case $(app jobs -d "$queue") in
            *aborted* | *canceled*) fail "the job was not printed" ;;
            *completed*) [ ! -e "$jobs/$number.prn" ] || break ;;
        esac
        sleep 1
    done
    [ -e "$jobs/$number.prn" ] || fail "the job did not finish"
    size=$(stat -c %s "$jobs/$number.prn")
    start=$(head -c $((${#expected} / 2)) "$jobs/$number.prn" | od -An -tx1 | tr -d ' \n')
    echo "$size bytes, starting with $start"
    if [ "$size" -lt 100000 ] || [ "$start" != "$expected" ]; then
        fail "wrong output from $driver"
    fi
}

print_page 1 canon canon--ip-7200--en 3c3f786d6c
print_page 2 pcl hp--laserjet-1320--en 1b45

echo "Checking the queues after a restart"
"$engine" restart "$container" > /dev/null
wait_for_server
queues=$(app printers)
for queue in canon pcl; do
    grep -qx "$queue" <<< "$queues" || fail "queue $queue is lost"
done

echo "All tests passed"
