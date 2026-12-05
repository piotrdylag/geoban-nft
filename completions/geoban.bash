# bash completion for geoban
_geoban() {
  local cur=${COMP_WORDS[COMP_CWORD]}
  if (( COMP_CWORD == 1 )); then
    mapfile -t COMPREPLY < <(compgen -W "apply print status ips remove countries --help --version" -- "$cur")
  elif [[ ${COMP_WORDS[1]} == ips ]]; then
    mapfile -t COMPREPLY < <(compgen -W "--plain" -- "$cur")
  elif [[ ${COMP_WORDS[1]} == apply ]] && (( COMP_CWORD == 2 )); then
    mapfile -t COMPREPLY < <(compgen -W "--refresh" -- "$cur")
  fi
}
complete -F _geoban geoban
