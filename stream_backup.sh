#!/bin/bash
#
# The shebang can be bypassed with "sh stream_backup.sh", and everything below
# assumes bash, starting with $EUID.
[ -n "${BASH_VERSION}" ] || { echo "Please run with bash" >&2; exit 3; }

set -o pipefail

if [ "$EUID" -ne 0 ]
  then echo "Please run as root"
  exit 1
fi

"$(dirname "$0")/check_deps.sh" || exit 3

function die () {
  local code=$1
  shift
  printf '%s\n' "$@" >&2
  exit "${code}"
}

# GNU split runs its --filter through $SHELL, which is the login shell of
# whoever started us and need not even be bash. Pin it to the interpreter
# running this script so the filter's own error handling behaves predictably.
SPLIT_SHELL=${BASH:-$(command -v bash)}
[ -x "${SPLIT_SHELL}" ] || die 3 "command not found: bash (needed by 'split --filter')"

SEND_LOG=""
NEW_SNAPSHOT=""
DELETE_PREVIOUS=false
CHUNK_SIZE="512M"
SOURCE_EPOCH=""
SNAPSHOT_FROM_OTHER_EPOCH=false

OPTSTRING=":r:b:p:e:c:s:B:S:d"

while getopts "${OPTSTRING}" opt; do
  case ${opt} in
    r)
      echo "Recipients file path: ${OPTARG}"
      RECIPIENTS_FILE=${OPTARG}
      ;;
    b)
      echo "Bucket: ${OPTARG}"
      BUCKET=${OPTARG}
      ;;
    p)
      echo "User-defined S3 prefix: ${OPTARG}"
      PREFIX=${OPTARG}
      ;;
    e)
      echo "Epoch: ${OPTARG}"
      EPOCH=${OPTARG}
      ;;
    c)
      echo "Storage Class: ${OPTARG}"
      SCLASS=${OPTARG}
      ;;
    s)
      echo "Subvolume to backup: ${OPTARG}"
      SUBV=${OPTARG}
      ;;
    B)
      echo "Branch from epoch: ${OPTARG}"
      SOURCE_EPOCH=${OPTARG}
      ;;
    S)
      echo "Chunks size: ${OPTARG}"
      CHUNK_SIZE=${OPTARG}
      ;;
    d) 
      echo "Will delete previous snapshot in the same epoch"
      DELETE_PREVIOUS=true
      ;;
    :)
      die 1 "Option -${OPTARG} needs an argument."
      ;;
    ?)
      die 1 "Invalid option: -${OPTARG}."
      ;;
  esac
done

shift $((OPTIND - 1))
[ $# -eq 0 ] || die 1 "Unexpected argument: $1"

if [ "" == "$RECIPIENTS_FILE" ] || [ "" == "$BUCKET" ] || [ "" == "$PREFIX" ] || [ "" == "$EPOCH" ] || [ "" == "$SCLASS" ] || [ "" == "$SUBV" ]; then
cat << EOF
Usage:
  -r path     : path to recipients file in age format
                see https://github.com/FiloSottile/age
  -b name     : S3 bucket name where to store the backup
  -p prefix   : a prefix to use in that bucket, use name of the
                machine you want to backup for example
  -e epoch    : a unique identifier for the epoch of the backup,
                if a new epoch is chosen, a full backup will be done,
                subsequent backups with the same epoch will be
                incremental
  -c class    : S3 storage class, see "aws s3 cp help" for
                supported classes
  -s path     : path of the subvolume to make a snapshot and backup
                of
  [-B epoch]  : use as a starting point when starting a new epoch.
                This is useful to break long chains of incremental
                backups into epochs of different periodicity
  [-S size]   : size of chunks to send to S3. Default to 512M
                K,M,G suffixes are supported
  [-d]        : when the upload succeeds, delete the older snapshot
                defaults to keep the old snapshot. Does not delete
                the previous snapshot if it is in a different epoch
EOF
        exit 1
fi

# Runs however the script ends, including on a signal, until the backup is
# complete. The next run must not chain from a snapshot whose upload did not
# finish, so it goes.
function on_exit () {
  local status=$?
  trap - EXIT ERR INT TERM HUP
  [ -n "${SEND_LOG}" ] && rm -f -- "${SEND_LOG}"
  [ "${status}" -ne 0 ] || status=1
  if [ -e "${NEW_SNAPSHOT}" ]; then
    echo "Something went wrong, deleting the snapshot this run created" >&2
    status=2
  fi
  discard_snapshot "${NEW_SNAPSHOT}"
  exit "${status}"
}

# The .incomplete file goes last, so that a snapshot that cannot be deleted is
# still never used as a parent.
function discard_snapshot () {
  if [ -e "$1" ] && ! btrfs subvolume delete "$1" >&2; then
    echo "ERROR: could not delete $1, the next backup will try again" >&2
  else
    rm -f -- "$1.incomplete"
  fi
}

function on_signal () {
  echo "ERROR: caught SIG$1, aborting" >&2
  exit 2
}

# Name of the newest complete snapshot in a snapshot directory, or nothing. Our
# snapshots are named after the second they were taken in, so anything that is
# not a plain number was not put there by this script.
function latest_snapshot () {
  local path
  for path in "$1"/*; do
    path=${path##*/}
    [[ "${path}" == +([0-9]) && ! -e "$1/${path}.incomplete" ]] && printf '%s\n' "${path}"
  done | sort -n | tail -n 1
}

# One run at a time per subvolume, and per subvolume rather than per epoch: with
# -B a run in one epoch reads a snapshot belonging to another, and with -d a run
# deletes one. The lock is held by the whole process tree, so a run whose upload
# is stuck still counts as a run in progress.
LOCK_DIR=/run/lock
[ -w "${LOCK_DIR}" ] || LOCK_DIR=${TMPDIR:-/tmp}
LOCK_NAME=${SUBV%/}
exec 9>"${LOCK_DIR}/stream_backup${LOCK_NAME//\//_}.lock" || exit 1
flock -n 9 \
  || die 1 "ERROR: another stream_backup.sh run is already working on ${SUBV}. Refusing to run two at once."

aws s3 ls "s3://${BUCKET}/${PREFIX}" >/dev/null 2>&1 \
  && echo "SECURITY WARNING: current AWS IAM entity is allowed to list bucket contents! This can allow an attacker using the same identity to overwrite files and ruin your backups!" >&2

SEQ=$(date +%s)

# Salting the file names in S3 is important as to prevent malevolent overwriting
SEQ_SALTED=${SEQ}_$(openssl rand -hex 8)
[ "${SEQ_SALTED}" != "${SEQ}_" ] || die 1 "ERROR: could not generate a random salt for the object names"

btrfs subvolume show "${SUBV}" >/dev/null 2>&1 || die 1 "Subvolume not found"

# Snapshots are not recursive: a subvolume nested inside this one is backed up
# as an empty directory.
NESTED=$(btrfs subvolume list -o "${SUBV}" 2>/dev/null | grep -v '[ /]\.stream_backup_' || true)
[ -z "${NESTED}" ] \
  || printf 'WARNING: nested subvolumes will be backed up as EMPTY directories:\n%s\n' "${NESTED}" >&2

EPOCH_DIR=${SUBV%/}/.stream_backup_${EPOCH}
NEW_SNAPSHOT=${EPOCH_DIR}/${SEQ}

PARENT_DIR=${EPOCH_DIR}
LAST_SNAPSHOT=$(latest_snapshot "${EPOCH_DIR}")

if [ -z "${LAST_SNAPSHOT}" ] && [ -n "${SOURCE_EPOCH}" ]; then
  PARENT_DIR=${SUBV%/}/.stream_backup_${SOURCE_EPOCH}
  LAST_SNAPSHOT=$(latest_snapshot "${PARENT_DIR}")
  [ -n "${LAST_SNAPSHOT}" ] \
    || die 1 "ERROR: Neither the current epoch nor the branch epoch has an existing snapshot"
  SNAPSHOT_FROM_OTHER_EPOCH=true
fi

# Restoring replays sequences in the order of these numbers.
if [ -n "${LAST_SNAPSHOT}" ] && [ "${SEQ}" -le "${LAST_SNAPSHOT}" ]; then
  die 1 "ERROR: sequence ${SEQ} is not newer than the last snapshot (${LAST_SNAPSHOT}): a backup ran this second already, or the clock has gone backwards"
fi

SEND_ARGS=()

if [ -z "${LAST_SNAPSHOT}" ]; then
  echo "No previous snapshot found for this epoch; making a full backup"
  DELETE_PREVIOUS=false
else
  PARENT_PATH=${PARENT_DIR}/${LAST_SNAPSHOT}
  SEND_ARGS+=(-p "${PARENT_PATH}")
fi

SEND_ARGS+=("${NEW_SNAPSHOT}")

trap on_exit EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP
trap 'exit 1' ERR

for ORPHAN in "${EPOCH_DIR}"/*.incomplete; do
  [ -e "${ORPHAN}" ] || continue
  echo "WARNING: deleting ${ORPHAN%.incomplete}, left behind by an interrupted backup" >&2
  discard_snapshot "${ORPHAN%.incomplete}"
done

# <snapshot>.incomplete exists for as long as the snapshot's upload is not known
# to have finished. It is a file beside the snapshot because btrfs cannot move a
# read-only snapshot to another directory.
mkdir -p -- "${EPOCH_DIR}"
: > "${NEW_SNAPSHOT}.incomplete"
btrfs subvolume snapshot -r "${SUBV}" "${NEW_SNAPSHOT}" || exit 1

SEND_LOG=$(mktemp) || exit 2

S3_SEQ_URL="s3://${BUCKET}/${PREFIX}/${EPOCH}/${SEQ_SALTED}"
# Without a size the AWS CLI streams 8MiB parts and hits the 10000 part limit
# just under 78GiB. split accepts suffixes numfmt does not, so a size that will
# not parse just leaves the hint unset.
EXPECTED_SIZE=$(numfmt --from=iec "${CHUNK_SIZE^^}" 2>/dev/null) || EXPECTED_SIZE=""
export RECIPIENTS_FILE S3_SEQ_URL SCLASS EXPECTED_SIZE

# stdout is the backup itself, and btrfs send writes progress as well as errors
# to stderr, so its stderr goes to a file and is shown only on failure.
if ! btrfs send "${SEND_ARGS[@]}" 2>"${SEND_LOG}" \
	| lz4 \
	| mbuffer -m 512M -q \
	| SHELL="${SPLIT_SHELL}" split -b "${CHUNK_SIZE}" --suffix-length 4 --filter \
	'set -o pipefail
	 age -R "${RECIPIENTS_FILE}" \
	   | aws s3 cp - "${S3_SEQ_URL}/${FILE}" --storage-class "${SCLASS}" \
	       ${EXPECTED_SIZE:+--expected-size "${EXPECTED_SIZE}"}'
then
  STATUS=("${PIPESTATUS[@]}")
  echo "ERROR: the backup stream failed (btrfs send=${STATUS[0]} lz4=${STATUS[1]}" \
       "mbuffer=${STATUS[2]} split, age or aws=${STATUS[3]})" >&2
  cat -- "${SEND_LOG}" >&2
  exit 2
fi

rm -f -- "${SEND_LOG}"
SEND_LOG=""

# We only write the subvolume information to S3 at the end, as a marker of completion of the backup
# having the subvolume information might help debugging tricky situations.
SNAPSHOT_INFO=$(btrfs subvolume show "${NEW_SNAPSHOT}")
[ -n "${SNAPSHOT_INFO}" ] || die 2 "ERROR: btrfs subvolume show ${NEW_SNAPSHOT} returned nothing"

printf '%s\n' "${SNAPSHOT_INFO}" | age -R "${RECIPIENTS_FILE}" | aws s3 cp - "${S3_SEQ_URL}/snapshot_info.dat" \
  || die 2 "ERROR: could not upload the completion marker for ${SEQ_SALTED}"

# The sequence is complete in S3, so this snapshot is now a valid parent for the
# next run. From here on nothing may touch it, so the traps come off.
rm -- "${NEW_SNAPSHOT}.incomplete"
trap - EXIT ERR INT TERM HUP

# We delete the snapshot from which we made an incremental backup:
# * If the user asked for it
# * If there is a previous snapshot in the first place
# * If the snapshot is not from another epoch
# The backup is already safe in S3 by now, so failing here is not a failed
# backup: exit code 4.
if     [ "${DELETE_PREVIOUS}" == true ] \
    && [ -n "${LAST_SNAPSHOT}" ] \
    && [ "${SNAPSHOT_FROM_OTHER_EPOCH}" == false ]; then
  btrfs subvolume delete "${PARENT_PATH}" \
    || die 4 "WARNING: the backup completed and is safe, but ${PARENT_PATH} could not be deleted; snapshots will pile up until this is dealt with"
fi

