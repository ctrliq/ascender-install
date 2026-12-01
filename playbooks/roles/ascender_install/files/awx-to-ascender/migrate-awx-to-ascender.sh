#!/bin/bash

# Move a deployment from the AWX kind to the Ascender kind, in place.
#
# The two kinds are different objects in different API groups, not aliases of
# one another, and Kubernetes cannot convert across groups. They also no longer
# name things the same way: deployment_type follows the kind, so an Ascender
# calls its database ascender, labels its objects ascender-operator, and mounts
# an <name>-ascender-configmap, where an AWX says awx in all three.
#
# That last part is what makes this more than a relabelling. deployment_type
# appears in spec.selector.matchLabels on the two Deployments and the postgres
# StatefulSet, and a selector cannot be changed after creation, so those three
# have to be recreated rather than patched. The database has to be renamed as
# well, which no client may be connected to while it happens.
#
# So this is a migration with a window of downtime, not a swap. What it does not
# touch is the data: the volume claim comes from volumeClaimTemplates and
# carries no owner reference, the secrets outlive the resource because
# garbage_collect_secrets defaults to false, and the database is renamed rather
# than dumped and reloaded. An external database (type unmanaged) is not
# renamed at all: the operator reads its name and user from the secret.
#
# It will not run while the operator is upgrading postgres, or before it has.
# That upgrade starts only from a running pod of the older StatefulSet, and this
# deletes the StatefulSet, so migrating first would leave the operator to start
# an empty database beside the real one.
#
# This is not the script that renames the operator's own objects. That is
# rename-operator-objects.sh, and README.md says which you want.
#
# Usage:
#   ./hack/migrate-awx-to-ascender.sh -n <namespace> <name>            # shows the plan
#   ./hack/migrate-awx-to-ascender.sh -n <namespace> <name> --apply    # performs it
#   ./hack/migrate-awx-to-ascender.sh -n <namespace> <name> --rollback --state-dir <dir> --apply
#
# --expect-pg-version <n>  the postgres major the operator runs (default 18)
#
# It prints the plan and changes nothing unless --apply is given. A finished
# run writes <state-dir>/done.

set -euo pipefail

# The state directory holds a copy of the postgres secret, password included,
# so everything this writes is for its owner alone, whatever the caller's umask.
umask 077

NAMESPACE=""
NAME=""
APPLY=false
ROLLBACK=false
FORCE=false
RESUME=false
NO_WAIT=false
STATE_DIR=""
WAIT_TIMEOUT=600
# supported_pg_version in roles/installer/vars/main.yml. Keep the two together.
EXPECT_PG_VERSION=18

# Every kind the installer role creates. An object belongs to the deployment if
# it carries an owner reference to the custom resource, so the set is discovered
# rather than assumed, and this list only bounds where to look.
KINDS="deployment,statefulset,service,ingress,configmap,secret,serviceaccount,role,rolebinding,cronjob,job,persistentvolumeclaim"

usage() {
    sed -n '3,40p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

log()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --apply)        APPLY=true; shift ;;
        --rollback)     ROLLBACK=true; shift ;;
        --resume)       RESUME=true; shift ;;
        --force)        FORCE=true; shift ;;
        --no-wait)      NO_WAIT=true; shift ;;
        --state-dir)    STATE_DIR="$2"; shift 2 ;;
        --timeout)      WAIT_TIMEOUT="$2"; shift 2 ;;
        --expect-pg-version) EXPECT_PG_VERSION="$2"; shift 2 ;;
        -h|--help)      usage 0 ;;
        -*)             die "unknown option $1" ;;
        *)              [ -z "$NAME" ] || die "give one name, got '$NAME' and '$1'"; NAME="$1"; shift ;;
    esac
done

[ -n "$NAME" ] || usage 1
[ -n "$NAMESPACE" ] || die "a namespace is required, pass -n"
command -v kubectl >/dev/null || die "kubectl is not on PATH"

KC="kubectl -n $NAMESPACE"

# The installer's Route and HTTPRoute kinds exist only on some clusters, and
# naming one the cluster does not serve fails the whole get, so each is looked
# for only where it is served.
for kind in route.route.openshift.io httproute.gateway.networking.k8s.io; do
    if $KC get "$kind" >/dev/null 2>&1; then
        KINDS="$KINDS,$kind"
    fi
done

# resource.group, kubectl's fully qualified form. It reads as a stutter only
# because each group is named after its product: the resource awx in the group
# awx.ansible.com, the resource ascender in ascender.ansible.com.
SRC_KIND=AWX;       SRC_TYPE=awx
DST_KIND=Ascender;  DST_TYPE=ascender
SRC_RES=awx.awx.ansible.com
DST_RES=ascender.ascender.ansible.com
DST_API=ascender.ansible.com/v1beta1

if $ROLLBACK; then
    SRC_KIND=Ascender;  SRC_TYPE=ascender
    DST_KIND=AWX;       DST_TYPE=awx
    SRC_RES=ascender.ascender.ansible.com
    DST_RES=awx.awx.ansible.com
    DST_API=awx.ansible.com/v1beta1
fi

[ -n "$STATE_DIR" ] || STATE_DIR="migrate-${NAMESPACE}-${NAME}-$(date +%Y%m%d%H%M%S)"

PG_SECRET=""
PG_POD=""


# ---------------------------------------------------------------- preflight --

step "Preflight"

$KC get "$DST_RES" >/dev/null 2>&1 \
    || die "the $DST_KIND CRD is not installed in this cluster, so there is nothing to migrate to"

if $RESUME; then
    [ -n "$STATE_DIR" ] || die "--resume needs the --state-dir of the run that stopped"
    [ -f "$STATE_DIR/source.json" ] || die "$STATE_DIR/source.json is missing, so there is nothing to resume from"
    [ -f "$STATE_DIR/inventory.txt" ] || die "$STATE_DIR/inventory.txt is missing, so there is nothing to resume from"
    log "  resuming from $STATE_DIR"
else
    $KC get "$SRC_RES" "$NAME" >/dev/null 2>&1 \
        || die "no $SRC_KIND named $NAME in namespace $NAMESPACE. If a previous run stopped part way, re-run with --resume --state-dir <dir>."
    $KC get "$DST_RES" "$NAME" >/dev/null 2>&1 \
        && die "$DST_KIND/$NAME already exists in $NAMESPACE. Both kinds name their Deployments, Services, StatefulSet and Secrets after the resource, so remove one before migrating."
    log "  $SRC_KIND/$NAME found, no $DST_KIND/$NAME in the way"
fi

# Migrating an unhealthy deployment turns one problem into two.
UNREADY=$($KC get deployment,statefulset -o json | python3 -c '
import json, sys
bad = []
for item in json.load(sys.stdin)["items"]:
    want = item.get("spec", {}).get("replicas", 1)
    got = item.get("status", {}).get("readyReplicas", 0)
    if want and got != want:
        bad.append("%s/%s %s/%s" % (item["kind"], item["metadata"]["name"], got, want))
print(", ".join(bad))
')
if [ -n "$UNREADY" ] && ! $RESUME; then
    if $FORCE; then
        log "  WARNING: not all replicas are ready ($UNREADY), continuing because --force was given"
    else
        die "not all replicas are ready ($UNREADY). Fix the deployment first, or pass --force."
    fi
else
    log "  every deployment and statefulset in the namespace is ready"
fi

# A Deployment that wants zero replicas passes the check above, and zero is
# where the operator holds web and task while it moves postgres to a new major.
# It is also where this script leaves them, so a resumed run expects it.
if ! $RESUME; then
    ZEROED=""
    for dep in "${NAME}-web" "${NAME}-task"; do
        if [ "$($KC get deployment "$dep" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)" = "0" ]; then
            ZEROED="${ZEROED:+$ZEROED, }$dep"
        fi
    done
    if [ -n "$ZEROED" ]; then
        if $FORCE; then
            log "  WARNING: $ZEROED scaled to zero, continuing because --force was given"
        else
            die "$ZEROED scaled to zero. The operator does that while it upgrades postgres, so wait for it to finish and bring them back, or pass --force if you scaled them yourself."
        fi
    fi
fi

# The operator reads the database from the secret the spec names in
# postgres_configuration_secret, and only without one from
# <name>-postgres-configuration, so this does the same. A resumed run asks the
# saved spec, since the resource may already be gone.
if $RESUME; then
    SPEC_SECRET=$(python3 -c '
import json, sys
print((json.load(open(sys.argv[1])).get("spec") or {}).get("postgres_configuration_secret") or "")
' "$STATE_DIR/source.json")
else
    SPEC_SECRET=$($KC get "$SRC_RES" "$NAME" -o jsonpath='{.spec.postgres_configuration_secret}')
fi
PG_SECRET="${SPEC_SECRET:-${NAME}-postgres-configuration}"
log "  database configuration from secret $PG_SECRET"

$KC get secret "$PG_SECRET" >/dev/null 2>&1 \
    || die "no secret $PG_SECRET in $NAMESPACE, so the database cannot be read"

read -r PG_TYPE PG_DB PG_USER <<EOF
$($KC get secret "$PG_SECRET" -o json | python3 -c '
import base64, json, sys
data = json.load(sys.stdin)["data"]
get = lambda k: base64.b64decode(data.get(k, "")).decode() or "-"
print(get("type"), get("database"), get("username"))
')
EOF

log "  database $PG_DB, user $PG_USER, type $PG_TYPE"

# The database is renamed in place, which means reaching into a postgres this
# operator manages. One someone else runs keeps its names: the operator reads
# them from the secret, so only the resource has to move.
MANAGED=true
[ "$PG_TYPE" = "managed" ] || MANAGED=false

PG_STS=""
if $MANAGED; then
    # <name>-postgres with no version is the oldest naming, which the operator
    # still upgrades from and then deletes, so it counts as a postgres here too.
    STSES=$($KC get statefulset -o name | sed -n "s|^statefulset.apps/\(${NAME}-postgres\(-[0-9][0-9]*\)\{0,1\}\)$|\1|p")
    STS_COUNT=$(printf '%s\n' "$STSES" | grep -c . || true)

    if [ "$STS_COUNT" -gt 1 ]; then
        die "found $STS_COUNT postgres StatefulSets ($(printf '%s' "$STSES" | tr '\n' ' ')). That is a postgres upgrade still running, or the leftovers of one. Wait for the operator to remove the older one, then re-run."
    elif [ "$STS_COUNT" -eq 1 ]; then
        PG_STS="$STSES"
        PG_VER="${PG_STS#"${NAME}-postgres"}"; PG_VER="${PG_VER#-}"
        if [ "$PG_VER" != "$EXPECT_PG_VERSION" ]; then
            die "$PG_STS is postgres ${PG_VER:-of the oldest, unversioned naming}, and the operator runs $EXPECT_PG_VERSION. It upgrades the database the next time it reconciles $SRC_KIND/$NAME, and only from a running pod of $PG_STS, which this script would delete. Wait for ${NAME}-postgres-$EXPECT_PG_VERSION to be ready and $PG_STS to be gone, then re-run.${PG_VER:+ If the operator really does run $PG_VER, pass --expect-pg-version $PG_VER.}"
        fi
        $KC get pod "${PG_STS}-0" >/dev/null 2>&1 \
            || die "could not find the postgres pod (looked for ${PG_STS}-0)"
        PG_POD="${PG_STS}-0"
        log "  postgres pod $PG_POD"
    elif $RESUME && [ "$PG_DB" = "$DST_TYPE" ] && [ "$PG_USER" = "$DST_TYPE" ]; then
        # The run being resumed renamed the database and then deleted the
        # StatefulSet, and the operator has not rebuilt it yet.
        log "  no postgres StatefulSet yet, and $PG_SECRET already names $DST_TYPE, so the database is done"
    else
        die "no postgres StatefulSet named ${NAME}-postgres or ${NAME}-postgres-<version> in $NAMESPACE"
    fi
else
    log "  $PG_SECRET says type '$PG_TYPE': the database keeps its name '$PG_DB' and user '$PG_USER', and only the resource moves"
fi

psql_super() { $KC exec "$PG_POD" -- psql -U postgres -v ON_ERROR_STOP=1 "$@"; }


# ---------------------------------------------------------------- inventory --

step "Inventory"

if $RESUME; then
    INVENTORY=$(cat "$STATE_DIR/inventory.txt")
    PODS=$(cat "$STATE_DIR/pods.txt" 2>/dev/null || true)
    COUNT=$(printf '%s\n' "$INVENTORY" | sed '/^$/d' | wc -l | tr -d ' ')
    log "  $COUNT objects recorded by the run being resumed"
else

SRC_UID=$($KC get "$SRC_RES" "$NAME" -o jsonpath='{.metadata.uid}')
log "  $SRC_KIND/$NAME uid $SRC_UID"

INVENTORY=$($KC get "$KINDS" -o json 2>/dev/null | python3 -c '
import json, sys
uid = sys.argv[1]
for item in json.load(sys.stdin)["items"]:
    meta = item["metadata"]
    for owner in meta.get("ownerReferences") or []:
        if owner.get("uid") == uid:
            print("%s/%s" % (item["kind"].lower(), meta["name"]))
' "$SRC_UID")

[ -n "$INVENTORY" ] || die "nothing in $NAMESPACE is owned by $SRC_KIND/$NAME, which is not what a running deployment looks like"

COUNT=$(printf '%s\n' "$INVENTORY" | wc -l | tr -d ' ')
log "  $COUNT objects carry its owner reference:"
printf '%s\n' "$INVENTORY" | sed 's/^/    /'

PODS=$($KC get pods -o json | python3 -c '
import json, sys
for pod in json.load(sys.stdin)["items"]:
    meta = pod["metadata"]
    print("%s %s" % (meta["name"], meta["uid"]))
' | sort)

fi

# The ones whose selector carries deployment_type, which cannot be changed. An
# external database has no StatefulSet here, and a resumed run may find the
# StatefulSet already gone.
RECREATE="deployment/${NAME}-web deployment/${NAME}-task${PG_STS:+ statefulset/$PG_STS}"

if $MANAGED; then
    DB_PLAN="rename the database $PG_DB to $DST_TYPE and the role $PG_USER to $DST_TYPE,
     then write both into $PG_SECRET"
else
    DB_PLAN="leave the external database alone: it stays $PG_DB, owned by $PG_USER"
fi

if ! $APPLY; then
    step "Plan"
    cat <<PLAN
  1. save $SRC_KIND/$NAME, the inventory and the pod uids to $STATE_DIR
  2. scale ${NAME}-web and ${NAME}-task to zero, and wait for their pods to go
       the deployment stops serving here, and starts again at step 7
  3. $DB_PLAN
  4. kubectl delete $SRC_RES $NAME --cascade=orphan
  5. delete the objects whose selector names the old deployment_type, which
     Kubernetes will not let anyone change in place:
$(printf '%s' "$RECREATE" | tr ' ' '\n' | sed 's/^/       /')
       the volume claim is not one of them and stays where it is
  6. create $DST_KIND/$NAME from the saved spec, and copy its status across
  7. wait for the operator to rebuild what step 5 removed, with $DST_TYPE names
  8. repoint owner references, drop the leftover ${NAME}-${SRC_TYPE}-* configmaps
  9. verify nothing is left carrying $SRC_TYPE, and that the claim is the same one

  The data is never copied: the claim is kept and the database is renamed in place.
  Re-run with --apply.
PLAN
    exit 0
fi


# --------------------------------------------------------------------- save --

# A finished run's marker, cleared so that one stopped part way is never taken
# for finished, including a rollback that reuses the directory.
rm -f "$STATE_DIR/done"

if $RESUME; then
    step "Reusing the state in $STATE_DIR"
    # A directory saved by an earlier version, or under a looser umask.
    chmod 700 "$STATE_DIR"
    chmod 600 "$STATE_DIR"/*.json 2>/dev/null || true
else
    step "Saving state to $STATE_DIR"
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    # A fresh save may reuse the directory of an earlier run, such as a rollback
    # reusing the forward migration's. Its source.json would still say there is a
    # run to resume until the new one replaces it, so a save stopped before then
    # would leave --resume working from that older snapshot. It goes first.
    rm -f "$STATE_DIR/source.json" "$STATE_DIR/source.json.tmp"
    # source.json is what says there is a run to resume, to this script and to
    # the installer, so it appears last and whole: a run stopped before then
    # leaves nothing that asks for --resume.
    $KC get "$SRC_RES" "$NAME" -o json > "$STATE_DIR/source.json.tmp"
    $KC get secret "$PG_SECRET" -o json > "$STATE_DIR/postgres-configuration.json"
    printf '%s\n' "$INVENTORY" > "$STATE_DIR/inventory.txt"
    printf '%s\n' "$PODS" > "$STATE_DIR/pods.txt"
    mv -f "$STATE_DIR/source.json.tmp" "$STATE_DIR/source.json"
    log "  wrote postgres-configuration.json, inventory.txt, pods.txt, source.json"
fi


# A resumed run that finds $DST_KIND/$NAME already made is past the swap: the
# apps were stopped, the database renamed and the secret rewritten before it was
# created, and what runs now is the operator's rebuild. Stopping that again could
# leave it stopped, since an operator with auto_upgrade false does not reinstall
# workloads that exist, so this run goes straight to the steps after the swap.
SWAPPED=false
if $RESUME && $KC get "$DST_RES" "$NAME" >/dev/null 2>&1; then
    SWAPPED=true
fi

if $SWAPPED; then
    step "Skipping the stop and the rename, $DST_KIND/$NAME already exists and owns the rebuild"
else   # ------------------------------------- up to the swap, not indented --

# ------------------------------------------------------------ stop the apps --

step "Stopping the web and task deployments"

# The operator watches the Deployments it owns, so scaling one sets off a
# reconcile that would put the replicas back, perhaps while the database is
# being renamed. Zero in the resource keeps them at zero. The spec saved above
# is the one the new resource is made from, so the real counts come back with it.
if $KC get "$SRC_RES" "$NAME" >/dev/null 2>&1; then
    $KC patch "$SRC_RES" "$NAME" --type=merge \
        -p '{"spec":{"web_replicas":0,"task_replicas":0}}' >/dev/null
    log "  set web_replicas and task_replicas to zero on $SRC_KIND/$NAME"
fi

for dep in "${NAME}-web" "${NAME}-task"; do
    if $KC get deployment "$dep" >/dev/null 2>&1; then
        $KC scale deployment "$dep" --replicas=0 >/dev/null
        log "  scaled $dep to zero"
    fi
done

log "  waiting for their pods to go"
for _ in $(seq 1 60); do
    left=$($KC get pods -l "app.kubernetes.io/name in (${NAME}-web,${NAME}-task)" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" = "0" ] && break
    sleep 5
done

if ! $MANAGED || [ -z "$PG_POD" ]; then
    SESSIONS=0
else
    SESSIONS=$(psql_super -tAc "select count(*) from pg_stat_activity where datname='${PG_DB}'" | tr -d '[:space:]')
fi
if ! $MANAGED; then
    log "  the database is external, so no sessions are checked"
elif [ "${SESSIONS:-0}" != "0" ]; then
    if $FORCE; then
        log "  WARNING: $SESSIONS session(s) still on '$PG_DB', terminating them because --force was given"
        psql_super -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='${PG_DB}' and pid <> pg_backend_pid()" >/dev/null
    else
        die "$SESSIONS session(s) are still connected to '$PG_DB', and a database cannot be renamed while anything is using it. Stop whatever is connected, or pass --force to terminate them."
    fi
else
    log "  nothing is connected to '$PG_DB'"
fi


# ----------------------------------------------------------- rename the db --

step "Renaming the database and its role"

if ! $MANAGED; then
    log "  external database, left as $PG_DB owned by $PG_USER"
elif [ "$PG_DB" = "$DST_TYPE" ] && [ "$PG_USER" = "$DST_TYPE" ]; then
    log "  already named $DST_TYPE, nothing to rename"
else
    # The secret is written after both renames, so a run stopped between them
    # still names the old ones. Each rename asks the database what it has now.
    pg_has() { [ "$(psql_super -tAc "select 1 from $1 where $2='$3'" | tr -d '[:space:]')" = "1" ]; }
    rename_pg() {   # what, catalog, column, from, to
        if [ "$4" = "$5" ]; then
            return
        elif pg_has "$2" "$3" "$5"; then
            if pg_has "$2" "$3" "$4"; then
                die "both the $1 $4 and the $1 $5 exist, so it is not clear which one holds the data. Remove the one that does not, then re-run."
            fi
            log "  $1 already renamed to $5"
        elif pg_has "$2" "$3" "$4"; then
            psql_super -c "ALTER $(printf '%s' "$1" | tr '[:lower:]' '[:upper:]') \"$4\" RENAME TO \"$5\";" >/dev/null
            log "  $1 $4 -> $5"
        else
            die "neither the $1 $4 nor the $1 $5 exists in $PG_POD"
        fi
    }
    rename_pg database pg_database datname "$PG_DB" "$DST_TYPE"
    rename_pg role pg_roles rolname "$PG_USER" "$DST_TYPE"

    # A role rename clears an md5 password, because the role name is its salt:
    # the role is left with no password at all. scram-sha-256, which is the
    # default here, is unaffected, so the password is only rewritten when the
    # role has none or still has an md5 one. Asking after the rename, rather
    # than before, also catches a resumed run whose rename already cleared it.
    ENC=$(psql_super -tAc "select case when rolpassword is null or rolpassword like 'md5%' then 'reset' else 'keep' end from pg_authid where rolname='${DST_TYPE}'" | tr -d '[:space:]')
    if [ "$ENC" != "keep" ]; then
        PW=$($KC get secret "$PG_SECRET" -o jsonpath='{.data.password}' | base64 -d)
        psql_super -c "ALTER ROLE \"${DST_TYPE}\" WITH PASSWORD '${PW//\'/\'\'}';" >/dev/null
        log "  password rewritten from $PG_SECRET, the rename had cleared the md5 one"
    fi
fi

if $MANAGED; then
    $KC patch secret "$PG_SECRET" --type=merge -p "$(python3 -c '
import base64, json, sys
name = sys.argv[1]
enc = lambda v: base64.b64encode(v.encode()).decode()
print(json.dumps({"data": {"database": enc(name), "username": enc(name)}}))
' "$DST_TYPE")" >/dev/null
    log "  $PG_SECRET now says database $DST_TYPE, user $DST_TYPE"
fi


fi     # ------------------------------------------- end of: up to the swap --


# --------------------------------------------------------- swap the resource --

if $RESUME && ! $KC get "$SRC_RES" "$NAME" >/dev/null 2>&1; then
    step "Skipping the delete, $SRC_KIND/$NAME is already gone"
else
    step "Orphaning the children and removing $SRC_KIND/$NAME"
    $KC delete "$SRC_RES" "$NAME" --cascade=orphan --wait=true
    log "  $SRC_KIND/$NAME deleted, children orphaned"
fi

# The removal below comes before $DST_KIND/$NAME is created, so finding it
# means the removal is done, and what is there now is the operator's rebuild
# under the new names. Removing that again would only stop it a second time.
if $KC get "$DST_RES" "$NAME" >/dev/null 2>&1; then
    step "Skipping the removal, $DST_KIND/$NAME already exists and owns the rebuild"
else
    step "Removing what cannot be relabelled in place"

    for ref in $RECREATE; do
        if $KC get "$ref" >/dev/null 2>&1; then
            $KC delete "$ref" --wait=true >/dev/null
            log "  deleted $ref"
        fi
    done
    log "  the volume claims were not touched: $($KC get pvc -o name | tr '\n' ' ')"
fi

step "Creating $DST_KIND/$NAME"

python3 - "$STATE_DIR/source.json" "$DST_API" "$DST_KIND" > "$STATE_DIR/target.json" <<'PY'
import json, sys

source = json.load(open(sys.argv[1]))
meta = source["metadata"]
target = {
    "apiVersion": sys.argv[2],
    "kind": sys.argv[3],
    "metadata": {"name": meta["name"], "namespace": meta["namespace"]},
    "spec": source.get("spec", {}),
}
for field in ("labels", "annotations"):
    kept = {k: v for k, v in (meta.get(field) or {}).items()
            if k != "kubectl.kubernetes.io/last-applied-configuration"}
    if kept:
        target["metadata"][field] = kept
json.dump(target, sys.stdout, indent=2)
PY

if $KC get "$DST_RES" "$NAME" >/dev/null 2>&1; then
    log "  $DST_KIND/$NAME already exists, leaving its spec alone"
else
    $KC create -f "$STATE_DIR/target.json" >/dev/null
    log "  $DST_KIND/$NAME created"
fi
DST_UID=$($KC get "$DST_RES" "$NAME" -o jsonpath='{.metadata.uid}')
log "  uid $DST_UID"

STATUS=$(python3 -c '
import json, sys
status = json.load(open(sys.argv[1])).get("status") or {}
status.pop("conditions", None)
print(json.dumps({"status": status}))
' "$STATE_DIR/source.json")

if [ "$STATUS" != '{"status": {}}' ]; then
    $KC patch "$DST_RES" "$NAME" --subresource=status --type=merge -p "$STATUS" >/dev/null
    log "  status copied across"
fi


# ------------------------------------------------------------- re-own, tidy --

step "Repointing owner references at $DST_KIND/$NAME"

PATCH=$(python3 -c '
import json, sys
print(json.dumps({"metadata": {"ownerReferences": [{
    "apiVersion": sys.argv[1], "kind": sys.argv[2], "name": sys.argv[3],
    "uid": sys.argv[4], "controller": True, "blockOwnerDeletion": True,
}]}}))
' "$DST_API" "$DST_KIND" "$NAME" "$DST_UID")

while read -r ref; do
    [ -n "$ref" ] || continue
    case " $RECREATE " in *" $ref "*) continue ;; esac   # the operator makes these anew
    $KC get "$ref" >/dev/null 2>&1 || continue
    $KC patch "$ref" --type=merge -p "$PATCH" >/dev/null
    log "  $ref"
done < "$STATE_DIR/inventory.txt"

step "Dropping the configmaps named after the old deployment_type"

for cm in "${NAME}-${SRC_TYPE}-configmap" "${NAME}-${SRC_TYPE}-pre-stop-scripts"; do
    if $KC get configmap "$cm" >/dev/null 2>&1; then
        $KC delete configmap "$cm" >/dev/null
        log "  deleted configmap $cm"
    fi
done


# ------------------------------------------------------------------- verify --

if $NO_WAIT; then
    step "Not waiting for the rebuild, --no-wait was given"
else
    step "Waiting for the operator to rebuild the workloads"
    log "  this needs the operator running, and takes as long as a normal reconcile"
    if $KC wait --for=condition=Available "deployment/${NAME}-web" "deployment/${NAME}-task" \
        --timeout="${WAIT_TIMEOUT}s" >/dev/null 2>&1; then
        log "  web and task are Available again"
    else
        log "  WARNING: they did not come back within ${WAIT_TIMEOUT}s."
        log "  Check the operator's logs. Nothing here needs undoing: the resource, the"
        log "  database and the claim are all in their new state, and the operator will"
        log "  keep reconciling. --resume re-runs the tail of this safely."
    fi
fi

step "Verifying"

LEFTOVER=$($KC get "$KINDS" -o json 2>/dev/null | python3 -c '
import json, sys
old = sys.argv[1]
for item in json.load(sys.stdin)["items"]:
    meta = item["metadata"]
    labels = meta.get("labels") or {}
    if labels.get("app.kubernetes.io/component") == old \
       or labels.get("app.kubernetes.io/managed-by") == old + "-operator" \
       or ("-" + old + "-") in meta["name"]:
        print("%s/%s" % (item["kind"].lower(), meta["name"]))
' "$SRC_TYPE" || true)

if [ -n "$LEFTOVER" ]; then
    log "  still carrying $SRC_TYPE:"
    printf '%s\n' "$LEFTOVER" | sed 's/^/    /'
    log "  those are objects the operator has not rebuilt yet, or ones it does not manage."
else
    log "  nothing in $NAMESPACE is named or labelled $SRC_TYPE any more"
fi

# The postgres pod went with its statefulset and only comes back when the
# operator rebuilds it, so the database is checked if it is there and reported
# as pending if it is not. Either way it is not a reason to fail: the rename
# happened before anything was deleted.
if ! $MANAGED; then
    log "  the external database was not touched, and $PG_SECRET still names $PG_DB"
else
    # A resumed run may have found no StatefulSet at all. The operator names the
    # one it rebuilds after its postgres version.
    [ -n "$PG_POD" ] || PG_POD="${NAME}-postgres-${EXPECT_PG_VERSION}-0"
    if $KC get pod "$PG_POD" >/dev/null 2>&1; then
        FOUND=$(psql_super -tAc "select datname from pg_database where datname='${DST_TYPE}'" 2>/dev/null | tr -d '[:space:]' || true)
        if [ "$FOUND" = "$DST_TYPE" ]; then
            log "  database $DST_TYPE is there"
        else
            log "  WARNING: no database named $DST_TYPE was found"
        fi
    else
        log "  postgres is not running yet, so the database was not re-checked here."
        log "  It was renamed to $DST_TYPE before anything was deleted, and $PG_SECRET says so."
    fi
fi

log "  volume claims: $($KC get pvc -o name | tr '\n' ' ')"

# What the installer looks for to tell a finished move from one to resume.
date -u +%Y-%m-%dT%H:%M:%SZ > "$STATE_DIR/done"

step "Done"
log "  $NAME is now kind $DST_KIND with $DST_TYPE naming. State kept in $STATE_DIR."
log "  To reverse: $0 -n $NAMESPACE $NAME --rollback --state-dir $STATE_DIR --apply"
