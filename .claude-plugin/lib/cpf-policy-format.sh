# shellcheck shell=bash
# cpf-policy-format.sh -- print JSON the way prettier does with the bundled
# .prettierrc.json. Sourced, never executed.
#
# jq puts every array element on a line of its own; prettier keeps an array
# on one line when it fits in 80 columns. A .cpf/policy.json written with
# plain jq fails the project's own prettier gate.

# cpf_policy_format: JSON on stdin, formatted JSON on stdout.
cpf_policy_format() {
    jq -r '
        # Columns a string takes; prettier counts wide characters twice.
        def cols: [explode[] | if (. >= 4352 and . <= 4447) or (. >= 11904 and . <= 42191)
            or (. >= 44032 and . <= 55203) or (. >= 63744 and . <= 64255)
            or (. >= 65281 and . <= 65376) or (. >= 127744 and . <= 131071)
            or (. >= 131072 and . <= 262141) then 2 else 1 end] | add // 0;
        def fmt($ind; $col; $comma):
            ($ind + "  ") as $in
            | if type == "object" and length > 0 then
                to_entries as $e
                | "{\n" + ([range($e | length) as $i | $e[$i]
                    | ($in + (.key | tojson) + ": ") as $pre
                    | (if $i < ($e | length) - 1 then 1 else 0 end) as $c
                    | $pre + (.value | fmt($in; $pre | cols; $c))] | join(",\n"))
                  + "\n" + $ind + "}"
              elif type == "array" and length > 0 then
                length as $n
                | (if all(.[]; type != "object" and type != "array")
                    then "[" + (map(tojson) | join(", ")) + "]" else null end) as $flat
                | if $flat != null and $col + ($flat | cols) + $comma <= 80 then $flat
                  else "[\n" + ([range($n) as $i | .[$i]
                    | $in + fmt($in; ($in | length); (if $i < $n - 1 then 1 else 0 end))] | join(",\n"))
                    + "\n" + $ind + "]" end
              else tojson end;
        fmt(""; 0; 0)'
}
