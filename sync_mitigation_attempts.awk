# Input: Experiment 1 peer manifest, followed by the victim's rotated logs in time order.
BEGIN {
    print "switch_order,peer_id,peer_label,cohort,role,attempt,sync_start_seconds,sync_end_seconds,sync_outcome,td,error"
    year = strftime("%Y", start)
}
NR == FNR {
    split($0, fields, ",")
    label[fields[1]] = fields[2]
    cohort[fields[1]] = fields[3]
    role[fields[1]] = fields[4]
    next
}
function field(key,    token) {
    if (!match($0, "(^| )" key "=(\"([^\"\\\\]|\\\\.)*\"|[^ ]+)", token)) return ""
    sub(/^"/, "", token[2])
    sub(/"$/, "", token[2])
    return token[2]
}
function elapsed(    stamp, part, ts, delta, y) {
    stamp = field("t")
    split(stamp, part, /[-|:.]/)
    for (y = year - 1; y <= year + 1; y++) {
        ts = mktime(y " " part[1] " " part[2] " " part[3] " " part[4] " " part[5] " -1")
        delta = ts + ("0." part[6]) - start
        if (delta >= -2 && delta <= duration) return (delta > 0 ? delta : 0)
    }
    return -1
}
/msg="\[DL-ATTACK-EXP\] sync_(start|end)"/ {
    sec = elapsed()
    if (sec < 0) next
    peer = field("peer")
    if (field("msg") ~ /sync_start$/) {
        id[++n] = peer
        sequence[n] = ++count[peer]
        begin[n] = sprintf("%.3f", sec)
        td[n] = field("td")
        outcome[n] = "pending"
        pending[peer, count[peer]] = n
    } else if (ended[peer] < count[peer]) {
        row = pending[peer, ++ended[peer]]
        finish[row] = sprintf("%.3f", sec)
        err = field("err")
        if (err == "<nil>" || err == "nil" || err == "") outcome[row] = "cycle_ended"
        else {
            outcome[row] = (tolower(err) ~ /timeout/ ? "timeout" : "failed")
            gsub(/"/, "\"\"", err)
            error_text[row] = "\"" err "\""
        }
    }
}
END {
    OFS = ","
    for (i = 1; i <= n; i++) {
        p = id[i]
        known = (p in label)
        print i, p, (known ? label[p] : "unclassified"), (known ? cohort[p] : "unclassified"), \
            (known ? role[p] : "unclassified"), sequence[i], begin[i], finish[i], outcome[i], td[i], error_text[i]
    }
}
