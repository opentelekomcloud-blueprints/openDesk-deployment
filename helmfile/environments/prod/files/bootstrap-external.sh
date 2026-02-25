#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# Bootstraps external PostgreSQL and MariaDB databases for a production
# openDesk deployment by creating Kubernetes Jobs inside the cluster.
#
# The Jobs connect to the external RDS endpoints via headless Service+Endpoints
# resources (named "postgresql" / "mariadb") that this script creates, so the
# Job pods use the same in-cluster DNS names as the upstream Helm charts.
#
# Passwords are read from environment variables.
#
# Prerequisites:
#   - kubectl (configured for the target cluster)
#   - yq      (https://github.com/mikefarah/yq)
#
# Usage:
#   1. Copy bootstrap-external.env.example → bootstrap-external.env
#   2. Fill in fields: PG_HOST, PG_ADMIN_PASSWORD, MARIA_HOST, MARIA_ROOT_PASSWORD
#   4. source bootstrap-external.env
#   5. Run:  ./bootstrap-external.sh
#
# Optional:
#   DRY_RUN=true ./bootstrap-external.sh   # Print manifests without applying
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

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


# ── Helper: escape single quotes for SQL strings ────────────────────────────
sql_escape() { echo "${1//\'/\'\'}"; }

# ##############################################################################
# PostgreSQL Bootstrap
# ##############################################################################
generate_pg_manifests() {
  local init_user_script=""

  # Array of: username|password|connectionLimit
  local -a pg_users=(
    "keycloak_user|${DB_KEYCLOAK_PASSWORD}|200"
    "keycloak_extensions_user|${DB_KEYCLOAK_EXT_PASSWORD}|100"
    "notes_user|${DB_NOTES_PASSWORD}|100"
    "openproject_user|${DB_OPENPROJECT_PASSWORD}|200"
    "matrix_user|${DB_SYNAPSE_PASSWORD}|200"
    "notificationsapi_user|${DB_NOTIFICATIONS_PASSWORD}|100"
    "guardianmanagementapi_user|${DB_GUARDIAN_PASSWORD}|100"
    "authsession_user|${DB_AUTHSESSION_PASSWORD}|100"
    "selfservice_user|${DB_SELFSERVICE_PASSWORD}|100"
    "nextcloud_user|${DB_NEXTCLOUD_PASSWORD}|200"
    "xwiki_user|${DB_XWIKI_PASSWORD}|100"
  )

  init_user_script+='CURRENT_MAX_CONNECTIONS=$(psql -t -c "SHOW max_connections;" | xargs)
echo "Current set max_connections ($CURRENT_MAX_CONNECTIONS)."
'

  for entry in "${pg_users[@]}"; do
    IFS='|' read -r username password limit <<< "$entry"
    local escaped_pw
    escaped_pw=$(sql_escape "$password")

    init_user_script+="echo \"Working on ${username}...\"
if psql -tc \"SELECT 1 FROM pg_user WHERE usename = '${username}'\" | grep -q 1; then
  echo \"User already exists, updating.\"
  psql -c \"ALTER USER \\\"${username}\\\" WITH ENCRYPTED PASSWORD '${escaped_pw}' CONNECTION LIMIT ${limit}\";
else
  echo \"User does not exist, creating.\"
  psql -c \"CREATE USER \\\"${username}\\\" WITH ENCRYPTED PASSWORD '${escaped_pw}' CONNECTION LIMIT ${limit}\";
fi
"
  done

  # Array of: dbname|owner|extraParams
  local -a pg_databases=(
    "keycloak|keycloak_user|"
    "keycloak_extensions|keycloak_extensions_user|"
    "notes|notes_user|"
    "openproject|openproject_user|"
    "matrix|matrix_user|ENCODING 'UTF8' LC_COLLATE='C' LC_CTYPE='C' template=template0"
    "guardianmanagementapi|guardianmanagementapi_user|"
    "notificationsapi|notificationsapi_user|"
    "nubus_authsession|authsession_user|"
    "selfservice|selfservice_user|"
    "nextcloud|nextcloud_user|"
    "xwiki|xwiki_user|ENCODING 'UNICODE' template=template0"
  )

  local init_db_script=""
  for entry in "${pg_databases[@]}"; do
    IFS='|' read -r dbname owner extra <<< "$entry"
    init_db_script+="psql -tc \"SELECT 1 FROM pg_database WHERE datname = '${dbname}'\" | grep -q 1 || psql -c \"CREATE DATABASE ${dbname} ${extra}\";
psql -c \"ALTER DATABASE ${dbname} OWNER TO ${owner}\";
psql -c \"GRANT ALL PRIVILEGES ON DATABASE ${dbname} TO ${owner}\";
"
  done

  cat <<YAML
---
apiVersion: v1
kind: Secret
metadata:
  name: postgresql-external-job
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: postgresql-external-bootstrap
    app.kubernetes.io/component: bootstrap
stringData:
  init-wait.sh: |
    RETRIES=60
    until psql -c "select 1" > /dev/null 2>&1 || [ \$RETRIES -eq "0" ]; do
      echo "Waiting 5s for postgres server, \$((RETRIES--)) remaining attempts..."
      sleep 5
    done
    if [ \${RETRIES} -eq "0" ]; then
      echo "Maximum wait attempts exceeded, aborting".
      exit 1;
    fi
  init-user.sh: |
$(echo "$init_user_script" | sed 's/^/    /')
  init-db.sh: |
$(echo "$init_db_script" | sed 's/^/    /')
---
apiVersion: batch/v1
kind: Job
metadata:
  name: postgresql-external-bootstrap
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: postgresql-external-bootstrap
    app.kubernetes.io/component: bootstrap
spec:
  ttlSecondsAfterFinished: 300
  template:
    metadata:
      labels:
        app.kubernetes.io/name: postgresql-external-bootstrap
        app.kubernetes.io/component: bootstrap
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
          command:
            - /bin/sh
            - -c
            - "/mnt/bootstrap/init-wait.sh && /mnt/bootstrap/init-user.sh && /mnt/bootstrap/init-db.sh"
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
              value: "${PG_DATABASE:-postgres}"
          resources:
            limits:
              cpu: "1"
              memory: 512Mi
            requests:
              cpu: 100m
              memory: 128Mi
          volumeMounts:
            - mountPath: /mnt/bootstrap/
              name: bootstrap
              readOnly: true
      volumes:
        - name: bootstrap
          secret:
            secretName: postgresql-external-job
            defaultMode: 0550
      restartPolicy: Never
  backoffLimit: 4
YAML
}

# ##############################################################################
# MariaDB Bootstrap
# ##############################################################################
generate_maria_manifests() {
  local escaped_ox_pw
  escaped_ox_pw=$(sql_escape "$DB_OX_PASSWORD")

  cat <<YAML
---
apiVersion: v1
kind: Secret
metadata:
  name: mariadb-external-job
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: mariadb-external-bootstrap
    app.kubernetes.io/component: bootstrap
stringData:
  init-wait.sh: |
    RETRIES=10
    until mariadb-admin status --host=mariadb --user=root --password=\${MARIADB_ROOT_PASSWORD} > /dev/null 2>&1 || [ \$RETRIES -eq 0 ]; do
      echo "Waiting 30s for mariadb server, \$((RETRIES--)) remaining attempts..."
      sleep 30
    done
    if [ \${RETRIES} -eq "0" ]; then
      echo "Maximum wait attempts exceeded, aborting".
      exit 1;
    fi
  init-user-data.sql: |
    CREATE USER IF NOT EXISTS "openxchange_user"@"%" IDENTIFIED BY "${escaped_ox_pw}";
    ALTER USER "openxchange_user"@"%" WITH MAX_USER_CONNECTIONS 200;
    ALTER USER "openxchange_user"@"%" IDENTIFIED BY "${escaped_ox_pw}";
  init-user.sh: |
    mariadb --host=mariadb --user=root --password=\${MARIADB_ROOT_PASSWORD}
  init-db.sh: |
    mariadb --host=mariadb --user=root --password=\${MARIADB_ROOT_PASSWORD} -e "CREATE DATABASE IF NOT EXISTS openxchange_dummy;"
    mariadb --host=mariadb --user=root --password=\${MARIADB_ROOT_PASSWORD} -e 'GRANT ALL PRIVILEGES ON openxchange_dummy.* TO "openxchange_user"@"%";'
    mariadb --host=mariadb --user=root --password=\${MARIADB_ROOT_PASSWORD} -e "FLUSH PRIVILEGES;"
---
apiVersion: batch/v1
kind: Job
metadata:
  name: mariadb-external-bootstrap
  namespace: "${NAMESPACE}"
  labels:
    app.kubernetes.io/name: mariadb-external-bootstrap
    app.kubernetes.io/component: bootstrap
spec:
  ttlSecondsAfterFinished: 300
  template:
    metadata:
      labels:
        app.kubernetes.io/name: mariadb-external-bootstrap
        app.kubernetes.io/component: bootstrap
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
          command:
            - /bin/bash
            - -c
            - "/mnt/bootstrap/init-wait.sh && /mnt/bootstrap/init-user.sh < /mnt/bootstrap/init-user-data.sql && /mnt/bootstrap/init-db.sh"
          env:
            - name: MARIADB_HOST
              value: "mariadb"
            - name: MARIADB_ROOT_PASSWORD
              value: "${MARIA_ROOT_PASSWORD}"
          resources:
            limits:
              cpu: "1"
              memory: 512Mi
            requests:
              cpu: 100m
              memory: 128Mi
          volumeMounts:
            - mountPath: /mnt/bootstrap/
              name: bootstrap
              readOnly: true
      volumes:
        - name: bootstrap
          secret:
            secretName: mariadb-external-job
            defaultMode: 0550
      restartPolicy: Never
  backoffLimit: 4
YAML
}

# ##############################################################################
# Main
# ##############################################################################


MANIFESTS=""
MANIFESTS+="$(generate_pg_manifests)"
MANIFESTS+=$'\n'
MANIFESTS+="$(generate_maria_manifests)"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "$MANIFESTS"
  exit 0
fi

echo "═══════════════════════════════════════════════════════════════════════"
echo " openDesk — Bootstrap External Databases"
echo " Namespace:  ${NAMESPACE}"
echo " PostgreSQL: ${PG_HOST}:${PG_PORT}"
echo " MariaDB:    ${MARIA_HOST}:${MARIA_PORT}"
echo "═══════════════════════════════════════════════════════════════════════"
echo ""

# Clean up previous runs
echo "» Cleaning up previous bootstrap jobs (if any)..."
kubectl delete job postgresql-external-bootstrap -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete secret postgresql-external-job -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete job mariadb-external-bootstrap -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
kubectl delete secret mariadb-external-job -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true

echo "» Applying bootstrap manifests..."
echo "$MANIFESTS" | kubectl apply -f -

echo ""
echo "» Waiting for PostgreSQL bootstrap job to complete..."
if kubectl wait --for=condition=complete job/postgresql-external-bootstrap \
  -n "$NAMESPACE" --timeout=300s 2>/dev/null; then
  echo "✓ PostgreSQL bootstrap completed successfully."
  echo "── PostgreSQL logs ─────────────────────────────────────────────────"
  kubectl logs job/postgresql-external-bootstrap -n "$NAMESPACE" 2>/dev/null || true
else
  echo "✗ PostgreSQL bootstrap job failed or timed out."
  echo "── PostgreSQL logs ─────────────────────────────────────────────────"
  kubectl logs job/postgresql-external-bootstrap -n "$NAMESPACE" 2>/dev/null || true
  echo ""
  echo "Check: kubectl describe job/postgresql-external-bootstrap -n $NAMESPACE"
fi

echo ""
echo "» Waiting for MariaDB bootstrap job to complete..."
if kubectl wait --for=condition=complete job/mariadb-external-bootstrap \
  -n "$NAMESPACE" --timeout=300s 2>/dev/null; then
  echo "✓ MariaDB bootstrap completed successfully."
  echo "── MariaDB logs ────────────────────────────────────────────────────"
  kubectl logs job/mariadb-external-bootstrap -n "$NAMESPACE" 2>/dev/null || true
else
  echo "✗ MariaDB bootstrap job failed or timed out."
  echo "── MariaDB logs ────────────────────────────────────────────────────"
  kubectl logs job/mariadb-external-bootstrap -n "$NAMESPACE" 2>/dev/null || true
  echo ""
  echo "Check: kubectl describe job/mariadb-external-bootstrap -n $NAMESPACE"
fi

echo ""
echo "═══════════════════════════════════════════════════════════════════════"
echo " Bootstrap complete. Jobs will auto-delete after 5 minutes."