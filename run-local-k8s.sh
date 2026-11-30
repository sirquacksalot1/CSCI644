#!/usr/bin/env bash

set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$REPO_ROOT/simple-microservice-example-main"
PROFILE="csci644-assignment4"
NAMESPACE="csci644-a4"
DRIVER="${MINIKUBE_DRIVER:-docker}"
PORT_FORWARD_PID=""
PORT_FORWARD_LOG=""

cleanup() {
  status=$?
  trap - EXIT INT TERM
  set +e
  if [ -n "$PORT_FORWARD_PID" ]; then
    kill "$PORT_FORWARD_PID" 2>/dev/null
    wait "$PORT_FORWARD_PID" 2>/dev/null
  fi
  if [ -n "$PORT_FORWARD_LOG" ]; then
    if [ "$status" -ne 0 ]; then
      echo 'Port-forward log:'
      cat "$PORT_FORWARD_LOG" 2>/dev/null
    fi
    rm -f "$PORT_FORWARD_LOG"
  fi
  echo "Deleting Minikube profile $PROFILE ..."
  minikube delete -p "$PROFILE"
  exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for command in minikube kubectl make python3 curl; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Missing required command: $command" >&2
    exit 1
  fi
done
if [ ! -f "$APP_DIR/Makefile" ] || [ ! -f "$APP_DIR/MongoDB/init-db.js" ]; then
  echo "Assignment 3 application not found in $APP_DIR" >&2
  exit 1
fi

minikube start -p "$PROFILE" --driver="$DRIVER" --cpus="${MINIKUBE_CPUS:-2}" --memory="${MINIKUBE_MEMORY:-4096}"
for name in QuoteService ApiGateway FrontendApplication NGINX; do
  case "$name" in
    QuoteService) tag=quoteservice ;;
    ApiGateway) tag=apigateway ;;
    FrontendApplication) tag=frontend ;;
    NGINX) tag=nginx ;;
  esac
  echo "Building $tag image locally ..."
  minikube -p "$PROFILE" image build -t "csci644-$tag:a4" "$APP_DIR/$name"
done
kubectl --context "$PROFILE" create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl --context "$PROFILE" apply -f -
MONGO_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
kubectl --context "$PROFILE" -n "$NAMESPACE" create secret generic mongo-credentials \
  --from-literal=MONGO_INITDB_ROOT_USERNAME=root \
  --from-literal=MONGO_INITDB_ROOT_PASSWORD="$MONGO_PASSWORD" \
  --dry-run=client -o yaml | kubectl --context "$PROFILE" -n "$NAMESPACE" apply -f -
unset MONGO_PASSWORD

kubectl --context "$PROFILE" -n "$NAMESPACE" create configmap mongo-seed-script \
  --from-file=init-db.js="$APP_DIR/MongoDB/init-db.js" \
  --dry-run=client -o yaml | kubectl --context "$PROFILE" -n "$NAMESPACE" apply -f -

kubectl --context "$PROFILE" -n "$NAMESPACE" apply -f "$REPO_ROOT/k8s/assignment4.yaml"
kubectl --context "$PROFILE" -n "$NAMESPACE" rollout status deployment/mongodb --timeout=240s
kubectl --context "$PROFILE" -n "$NAMESPACE" rollout status deployment/redis --timeout=180s

if ! kubectl --context "$PROFILE" -n "$NAMESPACE" wait --for=condition=complete job/mongo-seed --timeout=240s; then
  kubectl --context "$PROFILE" -n "$NAMESPACE" logs job/mongo-seed --all-containers=true || true
  exit 1
fi

for deployment in quoteservice apigateway frontend nginx; do
  kubectl --context "$PROFILE" -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout=240s
done

PORT_FORWARD_LOG="$(mktemp)"
kubectl --context "$PROFILE" -n "$NAMESPACE" port-forward --address 127.0.0.1 service/nginx 8080:80 >"$PORT_FORWARD_LOG" 2>&1 &
PORT_FORWARD_PID=$!
ready=0

for attempt in $(seq 1 60); do
  if ! kill -0 "$PORT_FORWARD_PID" 2>/dev/null; then
    echo 'Port-forward process terminated' >&2
    exit 1
  fi
  if curl --fail --silent --max-time 3 http://localhost:8080/api/readyz >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done

if [ "$ready" -ne 1 ]; then
  echo 'Timed out waiting for application at localhost:8080' >&2
  exit 1
fi
cd "$APP_DIR"
make test-e2e BASE_URL=http://localhost:8080
