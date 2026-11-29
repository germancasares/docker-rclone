#!/bin/bash

set -e

# Announce version
echo "INFO: Running $(rclone --version | head -n 1)"

# Make sure sync/copy command is ok
if [ "$(echo "$RCLONE_CMD" | tr '[:lower:]' '[:upper:]')" != "SYNC" ] && [ "$(echo "$RCLONE_CMD" | tr '[:lower:]' '[:upper:]')" != "COPY" ] && [ "$(echo "$RCLONE_CMD" | tr '[:lower:]' '[:upper:]')" != "MOVE" ]
then
  echo "WARNING: rclone command '$RCLONE_CMD' is not supported by this container, please use sync/copy/move. Stopping."
  exit 1
fi

# Make sure dir command is ok
if [ "$(echo "$RCLONE_DIR_CMD" | tr '[:lower:]' '[:upper:]')" != "LS" ] && [ "$(echo "$RCLONE_DIR_CMD" | tr '[:lower:]' '[:upper:]')" != "LSF" ]
then
  echo "WARNING: rclone directory command '$RCLONE_DIR_CMD' is not supported by this container, please use ls or lsf. Stopping."
  exit 1
fi

# Make sure UID and GID are both supplied
if [ -z "$GID" -a ! -z "$UID" ] || [ -z "$UID" -a ! -z "$GID" ]
then
  echo "WARNING: Must supply both UID and GID or neither. Stopping."
  exit 1
fi

# Process UID and GID
if [ ! -z "$GID" ]
then

  #Get group name or add it
  GROUP=$(getent group "$GID" | cut -d: -f1)
  if [ -z "$GROUP" ]
  then
    GROUP="sync-g$GID"  # unique: the rclone base image already has a group named rclone
    addgroup --gid "$GID" "$GROUP"
  fi

  #get user or add it
  USER=$(getent passwd "$UID" | cut -d: -f1)
  if [ -z "$USER" ]
  then
    USER="sync-u$UID"
    adduser \
      --disabled-password \
      --gecos "" \
      --no-create-home \
      --ingroup "$GROUP" \
      --uid "$UID" \
      "$USER" >/dev/null
  fi
else
  USER=$(whoami)
fi

# cron_schedule <name> <value>: the value, with an @daily-style shortcut rewritten to its schedule.
cron_schedule() {
  local value=$2 schedule
  case "$(echo "$value" | tr '[:lower:]' '[:upper:]')" in
    *@YEARLY* | *@ANNUALLY* ) schedule="0 0 1 1 *";;
    *@MONTHLY* ) schedule="0 0 1 * *";;
    *@WEEKLY* ) schedule="0 0 * * 0";;
    *@DAILY* | *@MIDNIGHT* ) schedule="0 0 * * *";;
    *@HOURLY* ) schedule="0 * * * *";;
    *@* ) echo "WARNING: Cron shortcut $1=$value is not supported. Stopping." >&2; return 1;;
    * ) echo "$value"; return 0;;
  esac
  echo "INFO: Cron shortcut $1=$value re-written to $schedule" >&2
  echo "$schedule"
}

CRONS=$(cron_schedule CRON "$CRON")
VERIFY_CRONS=$(cron_schedule VERIFY_CRON "$VERIFY_CRON")

# Make sure the verify command is ok
if [ -n "$VERIFY_CRONS" ] && [ "$VERIFY_CMD" != check ] && [ "$VERIFY_CMD" != cryptcheck ]
then
  echo "WARNING: VERIFY_CMD '$VERIFY_CMD' is not supported, please use check or cryptcheck. Stopping."
  exit 1
fi

# Set time zone if passed in
if [ ! -z "$TZ" ]
then
  cp /usr/share/zoneinfo/$TZ /etc/localtime
  echo $TZ > /etc/timezone
fi

rm -f /tmp/sync.pid
# The run lock of sync.sh; writable by the UID the sync runs as.
: >/tmp/sync.lock
chmod 666 /tmp/sync.lock

# Check for source and destination ; launch config if missing
if [ -z "$SYNC_SRC" ] || [ -z "$SYNC_DEST" ]
then
  echo "INFO: No SYNC_SRC and SYNC_DEST found. Starting rclone config"
  su "$USER" -c "rclone config $RCLONE_OPTS"
  echo "INFO: Define SYNC_SRC and SYNC_DEST to start sync process."
else
  # SYNC_SRC and SYNC_DEST setup
  # run sync either once or in cron depending on CRON

  #Create fail URL if CHECK_URL is populated but FAIL_URL is not
  if [ ! -z "$CHECK_URL" ] && [ -z "$FAIL_URL" ]
  then
    FAIL_URL="${CHECK_URL}/fail"
  fi

  if [ -z "$CRONS" ]
  then
    echo "INFO: No CRON setting found. Running sync once."
    [ -n "$VERIFY_CRONS" ] && echo "WARNING: VERIFY_CRON needs CRON; no verify is scheduled"
    echo "INFO: Add CRON=\"0 0 * * *\" to perform sync every midnight"
    su "$USER" -c /sync.sh
  else
    if [ -z "$FORCE_SYNC" ]
    then
      echo "INFO: Add FORCE_SYNC=1 to perform a sync upon boot"
    else
      # A stopped boot sync (CRON_ABORT) must not stop the container: cron still has to start.
      su "$USER" -c /sync.sh || echo "WARNING: The boot sync ended with exit code $?"
    fi

    if [ ! -z "$SYNC_ONCE" ]
    then
      echo "INFO: SYNC_ONCE option activated. Stopping now."
      exit 0
    fi

    # Setup cron schedule
    crontab -d
    # Job output goes straight to the container log (the stdout of PID 1, this script).
    echo "$CRONS su $USER -c /sync.sh >>/proc/1/fd/1 2>&1" > /tmp/crontab.tmp
    if [ -n "$VERIFY_CRONS" ]
    then
      echo "INFO: $VERIFY_CMD of $SYNC_DEST scheduled at $VERIFY_CRONS"
      echo "$VERIFY_CRONS su $USER -c '/sync.sh verify' >>/proc/1/fd/1 2>&1" >> /tmp/crontab.tmp
    fi
    if [ -z "$CRON_ABORT" ]
    then
      echo "INFO: Add CRON_ABORT=\"0 6 * * *\" to cancel outstanding sync at 6am"
    else
      echo "$CRON_ABORT /sync-abort.sh >>/proc/1/fd/1 2>&1" >> /tmp/crontab.tmp
    fi
    crontab /tmp/crontab.tmp
    rm /tmp/crontab.tmp

    # Start cron
    echo "INFO: Starting crond ..."
    touch /tmp/crond.log
    crond -b -l 0 -L /tmp/crond.log
    echo "INFO: crond started"
    tail -F /tmp/crond.log
  fi
fi
