#!/usr/bin/env bash
# Which builds does a change need? The workflows ask this first, so that a
# change to a README, a board layout or the host software does not run the
# GHDL checks and the Vivado builds.
#
#   ci/changed.sh A..B     the files that differ between commits A and B
#   ci/changed.sh A...B    the files changed on B since it left A (a pull request)
#   ci/changed.sh --all    everything
#   ci/changed.sh -        file names on standard input, one a line (to try it)
#
# Prints two lines in the form of GitHub step outputs:
#   check=true|false       run ci/check.sh (ci.yml)
#   vivado=[...]           the entries of vivado.yml's build matrix, as JSON
# and, on standard error, what each file selected.
#
# A file that no rule below knows selects everything, and so does a range git
# cannot compare (a new branch, a forced push). When a build starts reading a
# file from a new place, add that place to classify().
set -uo pipefail
cd "$(dirname "$0")/.."

# tag | project directory | name of the artifact | BOARD
BUILDS="ch4|bml1/ch4|ch4|
ch5|bml1/ch5|ch5|
seg|bml1/seg|seg|
seg2|bml1/seg2|seg2|
litefury|litefury_canfd|litefury_canfd|
artix_m2|litefury_canfd|artix_m2_canfd|artix_m2
t1s|t1s_trigger|t1s_trigger|"
ALL="check $(echo "$BUILDS" | cut -d'|' -f1 | tr '\n' ' ')"

# The builds one changed file selects: "check" (ci/check.sh) and tags of BUILDS.
classify() {
    case $1 in
        # read by no build
        *.md | LICENSE | .gitignore | .dockerignore) ;;
        artix_m2_canfd/*) ;;                               # the card's schematic and layout
        litefury_canfd/sw/* | litefury_canfd/t32/*) ;;     # host software, debugger scripts
        t1s_trigger/pmod/* | t1s_trigger/tools/*) ;;       # the tap board, measurement scripts
        ci/runner/* | ci/docker/* | ci/vivado-install/*) ;; # setting up a runner machine
        src/*) ;;                                          # scratch files, checked nowhere

        # the checks and builds themselves
        ci/changed.sh) echo "$ALL" ;;
        ci/check.sh | ci/unisim_stub.vhd | .github/workflows/ci.yml) echo check ;;
        ci/vivado.sh | .github/workflows/vivado.yml) echo "${ALL#check }" ;;

        # simulation only
        can_timing/* | litefury_canfd/sim/* | t1s_trigger/sim/*) echo check ;;

        bml1/ch4/*) echo check ch4 ;;
        bml1/ch5/*) echo check ch5 ;;
        bml1/seg/* | bml1/seg.vhd) echo check seg ;;
        bml1/seg2/* | bml1/seg2.vhd) echo check seg2 ;;
        bml1/*) echo check ;;                              # loose tutorial files

        # the CAN FD core: both cards, and the t1s_trigger simulations
        third_party/* | .gitmodules) echo check litefury artix_m2 ;;
        litefury_canfd/constraints/artix_m2*) echo artix_m2 ;;
        litefury_canfd/constraints/litefury*) echo litefury ;;
        litefury_canfd/*) echo check litefury artix_m2 ;;

        t1s_trigger/*) echo check t1s ;;

        *) echo "$ALL" ;;
    esac
}

case ${1:-} in
    --all) selected=$ALL; echo "everything: asked for" >&2 ;;
    -) files=$(cat) ;;
    *..*)
        if ! files=$(git diff --name-only "$1" --); then
            selected=$ALL
            echo "everything: git cannot compare $1" >&2
        fi
        ;;
    *) echo "usage: ci/changed.sh A..B | A...B | --all | -" >&2; exit 2 ;;
esac

if [ -z "${selected+x}" ]; then
    selected=
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        tags=$(classify "$f")
        echo "$f: ${tags:-nothing}" >&2
        selected="$selected $tags"
    done <<< "$files"
fi

has() { case " $selected " in *" $1 "*) return 0 ;; esac; return 1; }

has check && echo check=true || echo check=false
json=
while IFS='|' read -r tag project name board; do
    has "$tag" || continue
    json="$json${json:+,}{\"project\":\"$project\",\"name\":\"$name\",\"board\":\"$board\"}"
done <<< "$BUILDS"
echo "vivado=[$json]"
