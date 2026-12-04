# Sourced by the recipe scripts from the app checkout root.
speaches_cache=/home/ubuntu/.cache/huggingface
speaches_userns=keep-id:uid=1000,gid=1000
speaches_limits=(--memory=12g --memory-swap=12g --cpus=4)

select_image() {
  speaches_aliases=model_aliases.json
  speaches_name=ninjy-speaches
  case "$1" in
    gpu)
      # 0.9.0-rc.3-cuda-12.6.3.
      speaches_image=ghcr.io/speaches-ai/speaches@sha256:5c6206a349e90b9a6782342917e72f84fc7cb60e8afd540f6aa625831ac1fd0f
      ;;
    cpu)
      speaches_image=ghcr.io/speaches-ai/speaches:latest-cpu
      speaches_aliases=model_aliases_cpu.json
      speaches_name=ninjy-speaches-cpu
      speaches_limits=(--memory=12g --memory-swap=12g --cpus=8)
      ;;
    *) printf 'Expected gpu or cpu, got %s\n' "$1" >&2; exit 2 ;;
  esac
}
