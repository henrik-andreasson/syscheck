#!/bin/bash

SYSCHECK_HOME="${SYSCHECK_HOME:-/opt/syscheck}" # use default if  unset
if [ ! -f "$SYSCHECK_HOME/syscheck.sh" ] ; then
  echo "Can't find $SYSCHECK_HOME/syscheck.sh"
  exit
fi

# Import common definitions
source "$SYSCHECK_HOME/config/syscheck-scripts.conf"

# script name, used when integrating with nagios/icinga
SCRIPTNAME=ocsp

# uniq ID of script (please use in the name of this file also for convinice for finding next availavle number)
SCRIPTID=10

# how many info/warn/error messages
NO_OF_ERR=11
initscript $SCRIPTID $NO_OF_ERR

default_script_getopt "$@"

# main part of script

matching_ocsp_cert_info() {
  local responder_id=$1 cert_info cert_id
  local -a identity_option=()
  shift

  if [[ $responder_id =~ ^[[:xdigit:]]{40}$ ]] ; then
    identity_option=(-ocspid)
  fi
  cert_info=$(openssl x509 -noout -nameopt oneline -subject -issuer -dates "${identity_option[@]}" "$@" 2>/dev/null) || return 1
  if (( ${#identity_option[@]} )) ; then
    cert_id=$(sed -n 's/^[[:space:]]*Public key OCSP hash: //p' <<< "$cert_info")
  else
    cert_id=$(sed -n 's/^subject= *//p' <<< "$cert_info")
  fi
  if [[ -n $cert_id && $cert_id == "$responder_id" ]] ; then
    printf '%s\n' "$cert_info"
    return 0
  fi
  return 1
}

ocsp_signer_info() {
  local responder_id=$1 response=$2 issuer=$3 line pem=
  [[ -n $responder_id ]] || return 1

  while IFS= read -r line ; do
    case $line in
      '-----BEGIN CERTIFICATE-----') pem=$line ;;
      '-----END CERTIFICATE-----')
        if [[ -n $pem ]] && matching_ocsp_cert_info "$responder_id" <<< "$pem"$'\n'"$line" ; then
          return 0
        fi
        pem=
        ;;
      *) [[ -z $pem ]] || pem+=$'\n'"$line" ;;
    esac
  done <<< "$response"

  matching_ocsp_cert_info "$responder_id" -in "$issuer"
}

ocsp_response_error() {
  local message="$1: $2"
  printlogmess -n "$SCRIPTNAME" -i "$SCRIPTID" -x "$SCRIPTINDEX" -l "$ERROR" -e "${ERRNO[10]}" -d "${DESCR[10]}" -1 "$message"
  ERRSTATUS=$((ERRSTATUS + 1))
  GLOBALMESSAGE="${GLOBALMESSAGE}; $message"
}

checkocsp() {

  local OPTIND opt OCSP_URL OCSP_ISSUER OCSP_CERT OCSP_CACHAIN EXPECTED_STATUS

  while getopts ":u:i:c:a:s:x:" opt; do
    case $opt in
     u)
        OCSP_URL="$OPTARG"
       ;;
     i)
        OCSP_ISSUER="$OPTARG"
       ;;
     c)
        OCSP_CERT="$OPTARG"
       ;;
     a)
        OCSP_CACHAIN="$OPTARG"
       ;;
     s)
        EXPECTED_STATUS="$OPTARG"
       ;;
     x)
        SCRIPTINDEX="$OPTARG"
         ;;
     \?)
       printverbose "Invalid option: -$OPTARG" >&2
       exit 1
       ;;
     :)
       printverbose "Option -$OPTARG requires an argument." >&2
       exit 1
       ;;
    esac
  done

  if [ "x$OCSP_ISSUER" = "x" ] ; then printverbose "ISSUER NOT SET" ; exit ; fi
  if [ "x$OCSP_CACHAIN" = "x" ] ; then printverbose "CHAIN NOT SET" ; exit ; fi
  if [ "x$OCSP_CERT" = "x" ] ; then printverbose "CERT NOT SET" ; exit ; fi


  if [ ! -f "$OCSP_CERT"  ] ; then
    printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[1]} -d "${DESCR[1]}" -1 "Can NOT find OCSP_CERT $OCSP_CERT"
    ERRSTATUS=$(expr $ERRSTATUS + 1)
    GLOBALMESSAGE="${GLOBALMESSAGE}; cannot read $OCSP_CERT"
    return 1
  fi

  if [ ! -f "$OCSP_ISSUER" ] ; then
    printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[1]} -d "${DESCR[1]}" -1 "Can NOT find OCSP_ISSUER $OCSP_ISSUER"
    ERRSTATUS=$(expr $ERRSTATUS + 1)
    GLOBALMESSAGE="${GLOBALMESSAGE}; cannot read $OCSP_ISSUER"
    return 1
  fi

	if [ ! -f "$OCSP_CACHAIN" ] ; then
    printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[1]} -d "${DESCR[1]}" -1 "Can NOT find OCSP_CACHAIN $OCSP_CACHAIN"
    ERRSTATUS=$(expr $ERRSTATUS + 1)
    GLOBALMESSAGE="${GLOBALMESSAGE}; cannot read $OCSP_CACHAIN"
    return 1
  fi

  if [ "x$PRINTVERBOSESCREEN" != "x" ] ; then
		    CERTINFO=$(openssl x509 -in "$OCSP_CERT" -noout  -subject -issuer -dates 2>&1)
        CERTINFO_SUBJECT=$(echo "$CERTINFO" | grep "^subject="    | sed 's#^subject=##')
        CERTINFO_ISSUER=$(echo "$CERTINFO" | grep "^issuer="      | sed 's#^issuer=##')
        CERTINFO_NOT_BEFORE=$(echo "$CERTINFO" | grep "^notBefore=" | sed 's#^notBefore=##')
        CERTINFO_NOT_AFTER=$(echo "$CERTINFO" | grep "^notAfter="   | sed 's#^notAfter=##')
        printverbose "### CERTINFO SUBJECT $CERTINFO_SUBJECT ###"
        printverbose "### CERTINFO ISSUER  $CERTINFO_ISSUER ####"
        printverbose "### CERTINFO NOT BEFORE  $CERTINFO_NOT_BEFORE ####"
        printverbose "### CERTINFO NOT AFTER   $CERTINFO_NOT_AFTER ####"
        printverbose "openssl ocsp -issuer $OCSP_ISSUER -cert $OCSP_CERT -CAfile $OCSP_CACHAIN -url $OCSP_URL"
    fi

    local openssl_stderr openssl_failed=0 openssl_diagnostic diagnostic
    local START STOP OCSPdeltaTns OCSPINFO OCSP_STATUS='' line status_prefix="$OCSP_CERT: "
    local responder_id signer_info
    local OCSP_RESPONDER_CERT_ISSUER OCSP_RESPONDER_CERT_SUBJECT
    local OCSP_RESPONDER_CERT_NOT_BEFORE OCSP_RESPONDER_CERT_NOT_AFTER
    local OCSP_RESPONDER_CERT_CHECK_VALIDITY OCSP_RESPONDER_CERT_CHECK_RETCODE

    if ! openssl_stderr=$(mktemp) ; then
      ocsp_response_error "$OCSP_CERT" "could not capture OpenSSL diagnostics"
      return 1
    fi
    START=$(date +"%s%3N")
    if ! OCSPINFO=$(openssl ocsp -timeout "${TIMEOUT}" -issuer "$OCSP_ISSUER" -cert "$OCSP_CERT" -CAfile "$OCSP_CACHAIN" -resp_text -url "$OCSP_URL" 2>| "$openssl_stderr") ; then
      openssl_failed=1
    fi
    STOP=$(date +"%s%3N")
    OCSPdeltaTns=$((STOP - START))
    openssl_diagnostic=$(< "$openssl_stderr")
    rm -f -- "$openssl_stderr"

    # OpenSSL can print a certificate status even when verification fails.
    if (( openssl_failed )) || [[ $openssl_diagnostic == *'Response Verify Failure'* ]] ; then
      diagnostic=$(grep -m1 '^Responder Error:' <<< "$OCSPINFO")
      if [[ -z $diagnostic && $openssl_diagnostic == *'Response Verify Failure'* ]] ; then
        diagnostic='Response Verify Failure'
      fi
      diagnostic=${diagnostic:-${openssl_diagnostic%%$'\n'*}}
      ocsp_response_error "$OCSP_CERT" "${diagnostic:-OpenSSL OCSP request failed}"
      return 1
    fi

    while IFS= read -r line ; do
      if [[ $line == "$status_prefix"* ]] ; then
        OCSP_STATUS=${line#"$status_prefix"}
        break
      fi
    done <<< "$OCSPINFO"
    case $OCSP_STATUS in
      good|revoked|unknown) ;;
      *)
        ocsp_response_error "$OCSP_CERT" "missing or invalid certificate status in OCSP response"
        return 1
        ;;
    esac

    responder_id=$(sed -n 's/^[[:space:]]*Responder Id: *//p' <<< "$OCSPINFO")
    signer_info=$(ocsp_signer_info "$responder_id" "$OCSPINFO" "$OCSP_ISSUER")
    OCSP_RESPONDER_CERT_ISSUER=$(sed -n 's/^issuer= *//p' <<< "$signer_info")
    OCSP_RESPONDER_CERT_SUBJECT=$(sed -n 's/^subject= *//p' <<< "$signer_info")
    OCSP_RESPONDER_CERT_NOT_BEFORE=$(sed -n 's/^notBefore=//p' <<< "$signer_info")
    OCSP_RESPONDER_CERT_NOT_AFTER=$(sed -n 's/^notAfter=//p' <<< "$signer_info")

    if [[ $PRINTVERBOSESCREEN == 1 ]] ; then
      printverbose "### OCSP DATE: $(sed -n 's/^ *This Update: //p' <<< "$OCSPINFO") ###"
      printverbose "### OCSP_RESPONDER_RESPONSE_STATUS: $(sed -n 's/^ *OCSP Response Status: //p' <<< "$OCSPINFO") ###"
    fi
    printverbose "### OCSP STATUS: $OCSP_STATUS ###"
    printverbose "### OCSP Responder CERT Subject: $OCSP_RESPONDER_CERT_SUBJECT  ###"
    printverbose "### OCSP Responder CERT Issuer: $OCSP_RESPONDER_CERT_ISSUER  ###"
    printverbose "### OCSP Responder CERT Not before: $OCSP_RESPONDER_CERT_NOT_BEFORE  ###"
    printverbose "### OCSP Responder CERT not after: $OCSP_RESPONDER_CERT_NOT_AFTER  ###"

    if [ "x${OCSP_STATUS}" == "x${EXPECTED_STATUS}" ] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $INFO -e ${ERRNO[6]} -d "${DESCR[6]}" -1 "${CERTINFO_SUBJECT}: $OCSP_STATUS/$EXPECTED_STATUS" -2 "${OCSPdeltaTns}"
    else
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $WARN -e ${ERRNO[10]} -d "${DESCR[10]}" -1 "${CERTINFO_SUBJECT}: $OCSP_STATUS/$EXPECTED_STATUS" -2 "${OCSPdeltaTns}"
      WARNSTATUS=$(expr $WARNSTATUS + 1)
      GLOBALMESSAGE="${GLOBALMESSAGE}; ${OCSP_RESPONDER_CERT_ISSUER:-$OCSP_CERT}"
    fi

    if [[ -z $signer_info ]] ; then
      diagnostic="could not identify the OCSP signing certificate"
    elif [[ -z $OCSP_RESPONDER_CERT_NOT_BEFORE || -z $OCSP_RESPONDER_CERT_NOT_AFTER ]] ; then
      diagnostic="missing OCSP signing certificate validity dates"
    else
      OCSP_RESPONDER_CERT_CHECK_VALIDITY=$(TZ=UTC LC_ALL=C "$SYSCHECK_HOME/lib/cmp_dates.py" "$OCSP_RESPONDER_CERT_NOT_BEFORE" "$OCSP_RESPONDER_CERT_NOT_AFTER" --warnminutes "${WARN_OCSP_RESPONDER_CERT_EXPIRE}" --errorminutes "${ERROR_OCSP_RESPONDER_CERT_EXPIRE}" 2>/dev/null)
      OCSP_RESPONDER_CERT_CHECK_RETCODE=$?
      if [[ -z $OCSP_RESPONDER_CERT_CHECK_VALIDITY ]] || (( OCSP_RESPONDER_CERT_CHECK_RETCODE > 3 )) ; then
        diagnostic="could not compare OCSP signing certificate dates (exit $OCSP_RESPONDER_CERT_CHECK_RETCODE)"
      fi
    fi

    if [[ -n $diagnostic ]] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[1]} -d "${DESCR[1]}" -1 "$OCSP_CERT: $diagnostic"
      ERRSTATUS=$((ERRSTATUS + 1))
      GLOBALMESSAGE="${GLOBALMESSAGE}; $OCSP_CERT: $diagnostic"

# ocsp responder cert has already expired
    elif [ $OCSP_RESPONDER_CERT_CHECK_RETCODE -eq 3 ] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[5]} -d "${DESCR[5]}" -1 "${OCSP_RESPONDER_CERT_ISSUER}" -2 "${OCSP_RESPONDER_CERT_CHECK_VALIDITY}"
      ERRSTATUS=$(expr $ERRSTATUS + 1)
      GLOBALMESSAGE="${GLOBALMESSAGE}; ${OCSP_RESPONDER_CERT_ISSUER}"

# ocsp responder cert has passed  configured error time
    elif [ $OCSP_RESPONDER_CERT_CHECK_RETCODE -eq 2 ] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[4]} -d "${DESCR[4]}" -1 "${OCSP_RESPONDER_CERT_ISSUER}" -2 "${OCSP_RESPONDER_CERT_CHECK_VALIDITY}"
      ERRSTATUS=$(expr $ERRSTATUS + 1)
      GLOBALMESSAGE="${GLOBALMESSAGE}; ${OCSP_RESPONDER_CERT_ISSUER}"

# ocsp responder cert has passed  configured warn time
    elif [ $OCSP_RESPONDER_CERT_CHECK_RETCODE -eq 1 ] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $WARN -e ${ERRNO[3]} -d "${DESCR[3]}" -1 "${OCSP_RESPONDER_CERT_ISSUER}" -2 "${OCSP_RESPONDER_CERT_CHECK_VALIDITY}"
      WARNSTATUS=$(expr $WARNSTATUS + 1)
      GLOBALMESSAGE="${GLOBALMESSAGE}; ${OCSP_RESPONDER_CERT_ISSUER}"

# ocsp responder cert is before any warn/error time
    elif [ $OCSP_RESPONDER_CERT_CHECK_RETCODE -eq 0 ] ; then
      printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $INFO -e ${ERRNO[2]} -d "${DESCR[2]}" -1 "${OCSP_RESPONDER_CERT_ISSUER}" -2 "${OCSP_RESPONDER_CERT_CHECK_VALIDITY}"

    fi


}


# global ERRSTATUS for all crl:s (0 is ok)
ERRSTATUS=0
WARNSTATUS=0
GLOBALMESSAGE=""


if [ ${#OCSP_TEST[@]} -eq 0 ] ; then
    SCRIPTINDEX=$(addOneToIndex $SCRIPTINDEX)
    printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[11]} -d "${DESCR[11]}"
    ERRSTATUS=$(expr $ERRSTATUS + 1)
    GLOBALMESSAGE="${GLOBALMESSAGE}; no OCSP_TEST directories configured"
fi

for i in "${!OCSP_TEST[@]}" ; do
    SCRIPTINDEX=$(addOneToIndex $SCRIPTINDEX)

    for ocsp_cert_to_test in "${OCSP_TEST[$i]}"/test_*_cert* ; do
      test_name=$(basename  "$ocsp_cert_to_test" | cut -f1,2 -d_ )
      expected_status=$(basename  "$ocsp_cert_to_test" | cut -f4 -d_ | cut -f1 -d\.)
      issuer_cert="${OCSP_TEST[$i]}/${test_name}_issuer.pem"
      cacerts="${OCSP_TEST[$i]}/${test_name}_cacerts.pem"
      printverbose "## Current test: cert: $ocsp_cert_to_test to URL: ${OCSP_URL[$i]} issuer: ${issuer_cert} cacerts: ${cacerts} -x ${SCRIPTINDEX}"
      checkocsp  -c "${ocsp_cert_to_test}" -u "${OCSP_URL[$i]}" -i "${issuer_cert}" -a "${cacerts}" -s "${expected_status}" -x "${SCRIPTINDEX}"
    done
done

# send the summary GLOBALMESSAGE (00)
export SCRIPTINDEX="00"
if [ "x${ERRSTATUS}" != "x0" ] ; then
     printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $ERROR -e ${ERRNO[7]} -d "${DESCR[7]}" -1 "${GLOBALMESSAGE}" -2 "${ERRSTATUS}" -3 "${WARNSTATUS}"
elif [ "x${WARNSTATUS}" != "x0" ] ; then
     printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $WARN  -e ${ERRNO[8]} -d "${DESCR[8]}" -1 "${GLOBALMESSAGE}" -2 "${ERRSTATUS}" -3 "${WARNSTATUS}"
else
     printlogmess -n ${SCRIPTNAME} -i ${SCRIPTID} -x ${SCRIPTINDEX} -l $INFO  -e ${ERRNO[9]} -d "${DESCR[9]}"
fi
