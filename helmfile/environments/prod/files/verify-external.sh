#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# verify-external.sh
#
# Verifies that the external PostgreSQL and MariaDB databases were initialised
# correctly by bootstrap-external.sh.  Runs a short-lived Job inside the
# cluster for each DB, connecting via the same in-cluster Service endpoints
# (postgresql / mariadb) used by the bootstrap Jobs.
#
# Usage:
#   source bootstrap-external.env
#   ./verify-external.sh
#
# Optional:
#   DRY_RUN=true ./verify-external.sh   # Print manifests without applying
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail


: "${NAMESPACE:?NAMESPACE is not set}"
: "${PG_ADMIN_USER:?PG_ADMIN_USER is not set}"
: "${PG_ADMIN_PASSWORD:?PG_ADMIN_PASSWORD is not set}"
: "${MARIA_ROOT_PASSWORD:?MARIA_ROOT_PASSWORD is not set}"



SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"


# ── Validate required variables ──────────────────────────────────────────────
required_vars=(
  NAMESPACE
  PG_HOST PG_PORT PG_ADMIN_USER PG_ADMIN_PASSWORD
  MARIA_HOST MARIA_PORT MARIA_ROOT_PASSWORD
  DB_KEYCLOAK_PASSWORD DB_KEYCLOAK_EXT_PASSWORD DB_SYNAPSE_PASSWORD
  DB_NEXTCLOUD_PASSWORD DB_NOTES_PASSWORD DB_OPENPROJECT_PASSWORD
  DB_XWIKI_PASSWORD DB_GUARDIAN_PASSWORD DB_NOTIFICATIONS_PASSWORD
  DB_SELFSERVICE_PASSWORD DB_AUTHSESSION_PASSWORD DB_OX_PASSWORD
)

missing=()
for var in "${required_vars[@]}"; do
  if [[ -z "${!var:-}" ]]; then
    missing+=("$var")
  fi
done

if [[ ${#missing[@]} -gt 0 ]]; then
  echo "ERROR: The following variables are not set"
  printf '  - %s\n' "${missing[@]}"
  echo ""
  exit 1
fi

# ── Resolve images template path ────────────────────────────────────────────
if [[ "$IMAGES_TEMPLATE" == /* ]]; then
  IMAGES_TEMPLATE_ABS="$IMAGES_TEMPLATE"
else
  IMAGES_TEMPLATE_ABS="$SCRIPT_DIR/$IMAGES_TEMPLATE"
fi

if [[ ! -f "$IMAGES_TEMPLATE_ABS" ]]; then
  echo "ERROR: Images template not found: $IMAGES_TEMPLATE_ABS"
  exit 1
fi

# ── Check prerequisites ─────────────────────────────────────────────────────
for cmd in yq kubectl; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: '$cmd' is required but not found in PATH."
    case $cmd in
      yq)      echo "  Install: https://github.com/mikefarah/yq#install" ;;
      kubectl) echo "  Install: https://kubernetes.io/docs/tasks/tools/" ;;
    esac
    exit 1
  fi
done

DRY_RUN="${DRY_RUN:-false}"

# ── Container images (extracted from images.yaml.gotmpl) ─────────────────────
PG_REGISTRY=$(yq -r '.images.postgresql.registry' "$IMAGES_TEMPLATE_ABS")
PG_REPO=$(yq -r '.images.postgresql.repository' "$IMAGES_TEMPLATE_ABS")
PG_TAG=$(yq -r '.images.postgresql.tag' "$IMAGES_TEMPLATE_ABS")
PG_IMAGE="${PG_REGISTRY}/${PG_REPO}:${PG_TAG}"

MARIA_REGISTRY=$(yq -r '.images.mariadb.registry' "$IMAGES_TEMPLATE_ABS")
MARIA_REPO=$(yq -r '.images.mariadb.repository' "$IMAGES_TEMPLATE_ABS")
MARIA_TAG=$(yq -r '.images.mariadb.tag' "$IMAGES_TEMPLATE_ABS")
MARIA_IMAGE="${MARIA_REGISTRY}/${MARIA_REPO}:${MARIA_TAG}"

DRY_RUN="${DRY_RUN:-false}"

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL verification script
#
# Users (values-postgresql.yaml.gotmpl, database.yaml.gotmpl defaults):
#   keycloak_user, notes_user, openproject_user, keycloak_extensions_user,
#   matrix_user, notificationsapi_user, guardianmanagementapi_user,
#   authsession_user, selfservice_user,
#   nextcloud_user  (nextcloud.type=postgresql → included),
#   xwiki_user      (xwiki.type=postgresql    → included)
#
# Databases (same source):
#   keycloak, keycloak_extensions, notes, openproject,
#   matrix (UTF8/C), guardianmanagementapi, notificationsapi,
#   nubus_authsession, selfservice,
#   nextcloud  (nextcloud.type=postgresql → included),
#   xwiki      (xwiki.type=postgresql    → included)
# ─────────────────────────────────────────────────────────────────────────────
read -r -d '' PG_VERIFY_SCRIPT << 'SCRIPT' || true
set -e
PASS=0; FAIL=0

check_user() {
  local u="$1"
  if psql -tAc "SELECT 1 FROM pg_user WHERE usename='${u}'" | grep -q 1; then
    echo "  ✓ user: ${u}"; PASS=$((PASS+1))
  else
    echo "  ✗ user: ${u}  (MISSING)"; FAIL=$((FAIL+1))
  fi
}

check_db() {
  local d="$1"
  if psql -tAc "SELECT 1 FROM pg_database WHERE datname='${d}'" | grep -q 1; then
    echo "  ✓ db:   ${d}"; PASS=$((PASS+1))
  else
    echo "  ✗ db:   ${d}  (MISSING)"; FAIL=$((FAIL+1))
  fi
}

echo "── PostgreSQL users ──────────────────────────────────────────────────"
check_user "keycloak_user"
check_user "keycloak_extensions_user"
check_user "notes_user"
check_user "openproject_user"
check_user "matrix_user"
check_user "notificationsapi_user"
check_user "guardianmanagementapi_user"
check_user "authsession_user"
check_user "selfservice_user"
check_user "nextcloud_user"
check_user "xwiki_user"

echo ""
echo "── PostgreSQL databases ──────────────────────────────────────────────"
check_db "keycloak"
check_db "keycloak_extensions"
check_db "notes"
check_db "openproject"
check_db "matrix"
check_db "guardianmanagementapi"
check_db "notificationsapi"
check_db "nubus_authsession"
check_db "selfservice"
check_db "nextcloud"
check_db "xwiki"

echo ""
echo "── Result ────────────────────────────────────────────────────────────"
echo "   ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ] || exit 1
SCRIPT

# ─────────────────────────────────────────────────────────────────────────────
# MariaDB verification script
#
# Users (values-mariadb.yaml.gotmpl defaults):
#   openxchange_user
#   nextcloud_user  → only if nextcloud.type=mariadb  (default: postgresql → SKIP)
#   xwiki_user      → only if xwiki.type=mariadb       (default: postgresql → SKIP)
#
# Databases:
#   openxchange_dummy
#   nextcloud db    → only if nextcloud.type=mariadb   (SKIP)
#   xwiki db        → only if xwiki.type=mariadb       (SKIP)
# ─────────────────────────────────────────────────────────────────────────────
read -r -d '' MARIA_VERIFY_SCRIPT << 'SCRIPT' || true
set -e
PASS=0; FAIL=0

check_user() {
  local u="$1"
  if mariadb --host=mariadb --user=root --password="${MARIADB_ROOT_PASSWORD}" \
      -sNe "SELECT 1 FROM mysql.user WHERE User='${u}'" | grep -q 1; then
    echo "  ✓ user: ${u}"; PASS=$((PASS+1))
  else
    echo "  ✗ user: ${u}  (MISSING)"; FAIL=$((FAIL+1))
  fi
}

check_db() {
  local d="$1"
  if mariadb --host=mariadb --user=root --password="${MARIADB_ROOT_PASSWORD}" \
      -sNe "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${d}'" | grep -q 1; then
    echo "  ✓ db:   ${d}"; PASS=$((PASS+1))
  else
    echo "  ✗ db:   ${d}  (MISSING)"; FAIL=$((FAIL+1))
  fi
}

echo "── MariaDB users ─────────────────────────────────────────────────────"
check_user "openxchange_user"

echo ""
echo "── MariaDB databases ─────────────────────────────────────────────────"
check_db "openxchange_dummy"

echo ""
echo "── Result ────────────────────────────────────────────────────────────"
echo "   ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ] || exit 1
SCRIPT

# ── Generate Job manifests ────────────────────────────────────────────────────
generate_manifests() {
  cat <<YAML
---
apiVersion: v1
kind: Secret
metadata:
  name: postgresql-verify-job
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: postgresql-verify
    app.kubernetes.io/component: verify
stringData:
  verify.sh: |
$(echo "$PG_VERIFY_SCRIPT" | sed 's/^/    /')
---
apiVersion: batch/v1
kind: Job
metadata:
  name: postgresql-verify
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: postgresql-verify
    app.kubernetes.io/component: verify
spec:
  ttlSecondsAfterFinished: 120
  template:
    metadata:
      labels:
        app.kubernetes.io/name: postgresql-verify
        app.kubernetes.io/component: verify
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1001
        fsGroup: 1001
      containers:
        - name: psql
          image: "${PG_IMAGE}"
          imagePullPolicy: IfNotPresent
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            readOnlyRootFilesystem: true
            seccompProfile:
              type: RuntimeDefault
          command: ["/bin/sh", "/mnt/verify/verify.sh"]
          env:
            - name: PGHOST
              value: "postgresql"
            - name: PGPORT
              value: "${PG_PORT}"
            - name: PGUSER
              value: "${PG_ADMIN_USER}"
            - name: PGPASSWORD
              value: "${PG_ADMIN_PASSWORD}"
            - name: PGDATABASE
              value: "postgres"
          resources:
            limits:
              cpu: "200m"
              memory: 128Mi
            requests:
              cpu: 50m
              memory: 64Mi
          volumeMounts:
            - mountPath: /mnt/verify/
              name: verify
              readOnly: true
      volumes:
        - name: verify
          secret:
            secretName: postgresql-verify-job
            defaultMode: 0550
      restartPolicy: Never
  backoffLimit: 0
---
apiVersion: v1
kind: Secret
metadata:
  name: mariadb-verify-job
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: mariadb-verify
    app.kubernetes.io/component: verify
stringData:
  verify.sh: |
$(echo "$MARIA_VERIFY_SCRIPT" | sed 's/^/    /')
---
apiVersion: batch/v1
kind: Job
metadata:
  name: mariadb-verify
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: mariadb-verify
    app.kubernetes.io/component: verify
spec:
  ttlSecondsAfterFinished: 120
  template:
    metadata:
      labels:
        app.kubernetes.io/name: mariadb-verify
        app.kubernetes.io/component: verify
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1001
        fsGroup: 1001
      containers:
        - name: mariadb
          image: "${MARIA_IMAGE}"
          imagePullPolicy: IfNotPresent
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
            readOnlyRootFilesystem: true
            seccompProfile:
              type: RuntimeDefault
          command: ["/bin/bash", "/mnt/verify/verify.sh"]
          env:
            - name: MARIADB_ROOT_PASSWORD
              value: "${MARIA_ROOT_PASSWORD}"
          resources:
            limits:
              cpu: "200m"
              memory: 128Mi
            requests:
              cpu: 50m
              memory: 64Mi
          volumeMounts:
            - mountPath: /mnt/verify/
              name: verify
              readOnly: true
      volumes:
        - name: verify
          secret:
            secretName: mariadb-verify-job
            defaultMode: 0550
      restartPolicy: Never
  backoffLimit: 0
YAML
}

# ── Main ──────────────────────────────────────────────────────────────────────
MANIFESTS="$(generate_manifests)"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "$MANIFESTS"
  exit 0
fi

# Clean up any previous verify runs
kubectl delete job    postgresql-verify      -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete secret postgresql-verify-job  -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete job    mariadb-verify         -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete secret mariadb-verify-job     -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true

echo "» Applying verification jobs..."
echo "$MANIFESTS" | kubectl apply -f -
echo ""

OVERALL=0

echo "» Waiting for PostgreSQL verification (timeout 120s)..."
if kubectl wait --for=condition=complete job/postgresql-verify \
    -n "$NAMESPACE" --timeout=120s 2>/dev/null; then
  echo "── PostgreSQL logs ──────────────────────────────────────────────────"
  kubectl logs job/postgresql-verify -n "$NAMESPACE" 2>/dev/null || true
  echo "✓ PostgreSQL: all checks passed."
else
  echo "── PostgreSQL logs ──────────────────────────────────────────────────"
  kubectl logs job/postgresql-verify -n "$NAMESPACE" 2>/dev/null || true
  echo "✗ PostgreSQL: one or more checks FAILED."
  OVERALL=1
fi

echo ""
echo "» Waiting for MariaDB verification (timeout 120s)..."
if kubectl wait --for=condition=complete job/mariadb-verify \
    -n "$NAMESPACE" --timeout=120s 2>/dev/null; then
  echo "── MariaDB logs ─────────────────────────────────────────────────────"
  kubectl logs job/mariadb-verify -n "$NAMESPACE" 2>/dev/null || true
  echo "✓ MariaDB: all checks passed."
else
  echo "── MariaDB logs ─────────────────────────────────────────────────────"
  kubectl logs job/mariadb-verify -n "$NAMESPACE" 2>/dev/null || true
  echo "✗ MariaDB: one or more checks FAILED."
  OVERALL=1
fi

echo ""
if [[ $OVERALL -eq 0 ]]; then
  echo "══════════════════════════════════════════════════════════"
  echo " ✓ All DB checks passed — bootstrap complete."
  echo "══════════════════════════════════════════════════════════"
else
  echo "══════════════════════════════════════════════════════════"
  echo " ✗ Some checks FAILED — re-run bootstrap-external.sh."
  echo "══════════════════════════════════════════════════════════"
  exit 1
fi
