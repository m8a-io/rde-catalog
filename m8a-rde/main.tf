# Template: m8a-rde — last updated: 2026-08-09
terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.18.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.2.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.6.0"
    }
  }
}

# ── Coder parameters ────────────────────────────────────────────

data "coder_parameter" "repo_url" {
  name        = "Repository URL"
  type        = "string"
  description = "GitHub repository to clone (e.g. https://github.com/m8a-io/zeus)."
  mutable     = false
}

data "coder_parameter" "service_path" {
  name        = "Service Path"
  type        = "string"
  description = "Path to the service within the repo containing .m8a/rde.yaml (e.g. apps/zeus). Use '.' for single-service repos."
  default     = "."
  mutable     = false
}

data "coder_parameter" "dotfiles_url" {
  name        = "Dotfiles URL"
  type        = "string"
  description = "Repository containing your dotfiles (optional)."
  default     = "https://github.com/m8a-io/default-dotfiles.git"
  mutable     = true
}

data "coder_parameter" "container_registries" {
  name        = "Container Registries"
  type        = "string"
  description = "Comma-separated list of registry URLs the workspace can publish to."
  default     = ""
  mutable     = true
}

# ── Parse repo URL and fetch .m8a/rde.yaml ─────────────────────

locals {
  repo_parts = regex("github\\.com/([^/]+)/([^/.]+?)(?:\\.git)?$", data.coder_parameter.repo_url.value)
  repo_owner = local.repo_parts[0]
  repo_name  = local.repo_parts[1]

  service_path = (
    data.coder_parameter.service_path.value == "." ||
    data.coder_parameter.service_path.value == ""
  ) ? "" : data.coder_parameter.service_path.value

  rde_file_path = local.service_path == "" ? ".m8a/rde.yaml" : "${local.service_path}/.m8a/rde.yaml"
  rde_url       = "https://raw.githubusercontent.com/${local.repo_owner}/${local.repo_name}/main/${local.rde_file_path}"
}

data "http" "rde_yaml" {
  url = local.rde_url
  request_headers = {
    Authorization = "token ${data.coder_external_auth.github.access_token}"
  }
}

# ── Decode rde.yaml and extract values ─────────────────────────

locals {
  rde       = try(yamldecode(data.http.rde_yaml.response_body), {})
  image     = try(local.rde.image, "m8aio/node-dev:0.2.10")
  namespace = try(local.rde.namespace, "zeus-dev")
  branch    = try(local.rde.branch, "main")
  cpu       = try(local.rde.resources.cpu, "2")
  memory    = try(local.rde.resources.memory, "2Gi")
  disk      = try(local.rde.resources.disk, "5Gi")

  # Flat list of {secret_name, key} for dynamic secret env mounting
  secret_env_vars = flatten([
    for s in try(local.rde.secrets, []) : [
      for key in s.env : {
        secret_name = s.k8s_secret
        key         = key
      }
    ]
  ])

  # Comma-separated env var names passed to init script for env file rendering
  rde_env_var_names = join(",", concat(
    keys(try(local.rde.env, {})),
    flatten([for s in try(local.rde.secrets, []) : s.env])
  ))

  # Frontend env vars with {workspace_name} resolved at Terraform time
  frontend_env_resolved = {
    for k, v in try(local.rde.frontend_env, {}) :
    k => replace(tostring(v), "{workspace_name}", lower(data.coder_workspace.me.name))
  }
  frontend_env_var_names = join(",", keys(local.frontend_env_resolved))

  # Init commands as newline-separated string passed to init script
  rde_init_commands = join("\n", [for cmd in try(local.rde.init, []) : cmd])

  # Services map keyed by name
  services = { for s in try(local.rde.services, []) : s.name => s }

  # Agent working directory within the clone
  agent_dir = local.service_path == "" ? "~/m8a" : "~/m8a/${local.service_path}"
}

# ── Providers ──────────────────────────────────────────────────

provider "kubernetes" {
  config_path = null
}

data "coder_external_auth" "github" {
  id = "github-oauth"
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# ── Coder agent ─────────────────────────────────────────────────

resource "coder_agent" "dev" {
  os   = "linux"
  arch = "amd64"
  dir  = local.agent_dir

  startup_script = <<EOT
    #!/bin/bash

    # Default shell files
    if [ ! -f ~/.profile ]; then cp /etc/skel/.profile $HOME; fi
    if [ ! -f ~/.bashrc ];  then cp /etc/skel/.bashrc $HOME;  fi

    # Ensure .zshrc exists
    if [ ! -f "$HOME/.zshrc" ]; then
      echo 'export ZSH="$HOME/.oh-my-zsh"' > ~/.zshrc
      echo 'ZSH_THEME="spaceship"' >> ~/.zshrc
      echo 'plugins=(git)' >> ~/.zshrc
      echo 'source $ZSH/oh-my-zsh.sh' >> ~/.zshrc
    fi
    if grep -q "source \$ZSH/oh-my-zsh.sh" ~/.zshrc && ! grep -q "export ZSH=" ~/.zshrc; then
      sed -i '1i export ZSH="$HOME/.oh-my-zsh"' ~/.zshrc
    fi

    # Git config
    git config --global url."https://$GITHUB_TOKEN@github.com/".insteadOf "https://github.com/"
    git config --global credential.helper store
    git config --global fetch.prune true
    git config --global user.email "${data.coder_workspace_owner.me.email}"
    git config --global user.name "${data.coder_workspace_owner.me.full_name}"

    REPO_URL="${data.coder_parameter.repo_url.value}"
    REPO_BRANCH="$M8A_REPO_BRANCH"
    CLONE_PATH="/home/dev/m8a"
    USER_BRANCH="${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"

    git config --global --add safe.directory "$CLONE_PATH"

    # Clone repo with user-branch logic
    if [ -z "$(ls -A "$CLONE_PATH" 2>/dev/null)" ]; then
      mkdir -p "$CLONE_PATH"
      echo "Initiating repo setup at $CLONE_PATH..."

      if git ls-remote --exit-code --heads "$REPO_URL" "$USER_BRANCH" >/dev/null 2>&1; then
        echo "Branch $USER_BRANCH found on remote. Cloning..."
        git clone --quiet --single-branch --branch "$USER_BRANCH" "$REPO_URL" "$CLONE_PATH"
      else
        echo "Branch $USER_BRANCH not found. Creating from $REPO_BRANCH..."
        if ! git clone --quiet --single-branch --branch "$REPO_BRANCH" "$REPO_URL" "$CLONE_PATH"; then
          echo "Error: Failed to clone $REPO_BRANCH"
          exit 1
        fi
        cd "$CLONE_PATH"
        git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
        git checkout -b "$USER_BRANCH"
        git push -u origin "$USER_BRANCH" || echo "Warning: Push failed. Changes are local only."
      fi
    else
      echo "$CLONE_PATH already exists, skipping clone."
    fi

    # Render API env file from injected env vars
    if [ -n "$M8A_ENV_TARGET" ] && [ -n "$M8A_RDE_ENV_VARS" ]; then
      ENV_FILE="$CLONE_PATH/$M8A_ENV_TARGET"
      mkdir -p "$(dirname "$ENV_FILE")"
      : > "$ENV_FILE"
      for key in $(echo "$M8A_RDE_ENV_VARS" | tr ',' ' '); do
        eval "val=\$$key"
        printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
      done
      echo "Wrote $M8A_ENV_TARGET"
    fi

    # Render frontend env file
    if [ -n "$M8A_FRONTEND_ENV_TARGET" ] && [ -n "$M8A_FRONTEND_ENV_VARS" ]; then
      FRONTEND_ENV_FILE="$CLONE_PATH/$M8A_FRONTEND_ENV_TARGET"
      mkdir -p "$(dirname "$FRONTEND_ENV_FILE")"
      : > "$FRONTEND_ENV_FILE"
      for key in $(echo "$M8A_FRONTEND_ENV_VARS" | tr ',' ' '); do
        eval "val=\$$key"
        printf '%s=%s\n' "$key" "$val" >> "$FRONTEND_ENV_FILE"
      done
      echo "Wrote $M8A_FRONTEND_ENV_TARGET"
    fi

    # Run init commands from rde.yaml (always from repo root)
    if [ -n "$M8A_RDE_INIT_COMMANDS" ]; then
      cd "$CLONE_PATH"
      echo "Running RDE init commands..."
      while IFS= read -r cmd; do
        [ -z "$cmd" ] && continue
        echo "  → $cmd"
        eval "$cmd" || echo "Warning: '$cmd' exited with error."
      done <<< "$M8A_RDE_INIT_COMMANDS"
    fi

    # Dotfiles
    DOTFILES_URL="${data.coder_parameter.dotfiles_url.value}"
    DEFAULT_DOTFILES_URL="https://github.com/m8a-io/default-dotfiles.git"

    if [ -n "$DOTFILES_URL" ]; then
      LAST_URL=""
      [ -f "$HOME/.dotfiles_url" ] && LAST_URL=$(cat "$HOME/.dotfiles_url")

      if [ "$DOTFILES_URL" != "$LAST_URL" ]; then
        rm -rf "$HOME/.dotfiles" "$HOME/dotfiles"

        install_default() {
          rm -rf "$HOME/dotfiles"
          if git clone "$DEFAULT_DOTFILES_URL" "$HOME/dotfiles"; then
            [ -x "$HOME/dotfiles/install.sh" ] && "$HOME/dotfiles/install.sh"
          fi
        }

        if git clone "$DOTFILES_URL" "$HOME/dotfiles"; then
          if   [ -x "$HOME/dotfiles/install.sh" ];   then "$HOME/dotfiles/install.sh"
          elif [ -x "$HOME/dotfiles/setup.sh" ];     then "$HOME/dotfiles/setup.sh"
          elif [ -x "$HOME/dotfiles/bootstrap.sh" ]; then "$HOME/dotfiles/bootstrap.sh"
          else install_default
          fi
        else
          install_default
        fi

        echo "$DOTFILES_URL" > "$HOME/.dotfiles_url"
      fi
    fi

    # Fix zsh permissions
    if [ -d "$HOME/.oh-my-zsh" ]; then
      chmod g-w,o-w "$HOME/.oh-my-zsh"
      [ -d "$HOME/.oh-my-zsh/custom" ] && chmod -R g-w,o-w "$HOME/.oh-my-zsh/custom"
    fi

    # Install m8a CLI
    mkdir -p $HOME/.local/bin
    curl -fL -o $HOME/.local/bin/m8a https://github.com/m8a-io/m8a-cli-releases/releases/latest/download/m8a-linux-amd64
    chmod +x $HOME/.local/bin/m8a

    # m8a CLI wrapper for 'source' subcommand (idempotent)
    if ! grep -q 'command m8a source' ~/.zshrc 2>/dev/null; then
      cat <<'EOF' >> ~/.zshrc
m8a() {
  if [ "$1" = "source" ]; then
    command m8a source "$@"
    [ $? -eq 0 ] && exec "$SHELL"
  else
    command m8a "$@"
  fi
}
EOF
    fi

    # PATH
    if ! grep -q 'export PATH=$HOME/.local/bin:$PATH' ~/.zshrc 2>/dev/null; then
      echo 'export PATH=$HOME/.local/bin:$PATH' >> ~/.zshrc
    fi

    export NPM_CONFIG_USERCONFIG=$HOME/.npmrc
  EOT
}

resource "coder_app" "antigravity" {
  agent_id     = coder_agent.dev.id
  slug         = "antigravity"
  display_name = "Antigravity"
  url          = "antigravity://coder.coder-remote/open?owner=${data.coder_workspace_owner.me.name}&workspace=${data.coder_workspace.me.name}&folder=/home/dev/m8a${local.service_path == "" ? "" : "/${local.service_path}"}&url=${data.coder_workspace.me.access_url}&windowId=_blank"
  icon         = "https://ap2.ch/wp-content/uploads/2025/11/google-antigravity-logo-icon-xxs.png"
  external     = true
}

# ── PVC ────────────────────────────────────────────────────────

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "m8a-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}-home"
    namespace = local.namespace
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = local.disk
      }
    }
    storage_class_name = "local-path"
  }
  wait_until_bound = false
  lifecycle {
    ignore_changes = [spec[0].volume_name]
  }
}

# ── Workspace pod ───────────────────────────────────────────────

resource "kubernetes_pod_v1" "dev" {
  count = data.coder_workspace.me.start_count

  lifecycle {
    precondition {
      condition     = data.http.rde_yaml.status_code == 200
      error_message = "No .m8a/rde.yaml found at ${local.rde_url} — workspace cannot start. Add .m8a/rde.yaml to your repo at service_path '${data.coder_parameter.service_path.value}'."
    }
  }

  metadata {
    name      = "m8a-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
    namespace = local.namespace
    labels = {
      "app.kubernetes.io/name"     = "m8a-rde"
      "app.kubernetes.io/instance" = "m8a-rde-${data.coder_workspace.me.id}"
      "m8a.io/workspace"           = lower(data.coder_workspace.me.name)
    }
  }

  spec {
    service_account_name = "default"
    security_context {
      run_as_user = "1000"
      fs_group    = "1000"
    }
    affinity {
      node_affinity {
        required_during_scheduling_ignored_during_execution {
          node_selector_term {
            match_expressions {
              key      = "dagger.affinity.key"
              operator = "In"
              values   = ["dagger-engine-node"]
            }
          }
        }
      }
    }

    # ── Dev container ──────────────────────────────────────────
    container {
      name              = lower(data.coder_workspace.me.name)
      image             = local.image
      image_pull_policy = "IfNotPresent"
      command           = ["sh", "-c", coder_agent.dev.init_script]

      resources {
        requests = {
          cpu    = local.cpu
          memory = local.memory
        }
        limits = {
          cpu    = local.cpu
          memory = local.memory
        }
      }

      security_context {
        run_as_user = "1001"
      }

      # Platform env vars
      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.dev.token
      }
      env {
        name  = "GITHUB_TOKEN"
        value = data.coder_external_auth.github.access_token
      }
      env {
        name  = "_EXPERIMENTAL_DAGGER_RUNNER_HOST"
        value = "unix:///var/run/buildkit/buildkitd.sock"
      }
      env {
        name  = "M8A_CI_PROXY"
        value = "localhost:8081"
      }
      env {
        name  = "M8A_CONTAINER_REGISTRIES"
        value = data.coder_parameter.container_registries.value
      }

      # RDE metadata for init script
      env {
        name  = "M8A_REPO_BRANCH"
        value = local.branch
      }
      env {
        name  = "M8A_ENV_TARGET"
        value = try(local.rde.env_target, "")
      }
      env {
        name  = "M8A_RDE_ENV_VARS"
        value = local.rde_env_var_names
      }
      env {
        name  = "M8A_FRONTEND_ENV_TARGET"
        value = try(local.rde.frontend_env_target, "")
      }
      env {
        name  = "M8A_FRONTEND_ENV_VARS"
        value = local.frontend_env_var_names
      }
      env {
        name  = "M8A_RDE_INIT_COMMANDS"
        value = local.rde_init_commands
      }

      # Static env vars from rde.yaml
      dynamic "env" {
        for_each = try(local.rde.env, {})
        content {
          name  = env.key
          value = tostring(env.value)
        }
      }

      # Frontend env vars (workspace_name already resolved by Terraform)
      dynamic "env" {
        for_each = local.frontend_env_resolved
        content {
          name  = env.key
          value = env.value
        }
      }

      # Secret env vars from k8s Secrets (ESO-managed)
      dynamic "env" {
        for_each = { for v in local.secret_env_vars : "${v.secret_name}/${v.key}" => v }
        content {
          name = env.value.key
          value_from {
            secret_key_ref {
              name = env.value.secret_name
              key  = env.value.key
            }
          }
        }
      }

      volume_mount {
        mount_path = "/home/dev"
        name       = "home"
        read_only  = false
      }
      volume_mount {
        mount_path = "/var/run/buildkit"
        name       = "varrundagger"
        read_only  = false
      }
    }

    # ── CI engine proxy sidecar ────────────────────────────────
    container {
      name              = "ci-engine-proxy"
      image             = "m8aio/ci-engine:0.5.0"
      image_pull_policy = "Always"
      command           = ["ci-engine", "proxy"]

      resources {
        requests = {
          cpu    = "100m"
          memory = "128Mi"
        }
        limits = {
          cpu    = "500m"
          memory = "512Mi"
        }
      }

      security_context {
        run_as_user = "1001"
      }

      env {
        name  = "_EXPERIMENTAL_DAGGER_CLI_BIN"
        value = "/usr/local/bin/dagger"
      }
      env {
        name  = "DAGGER_BINARY"
        value = "/usr/local/bin/dagger"
      }
      env {
        name  = "_EXPERIMENTAL_DAGGER_RUNNER_HOST"
        value = "tcp://dagger-engine.dagger.svc.cluster.local:1234"
      }
      env {
        name  = "DAGGER_RUNNER_HOST"
        value = "tcp://dagger-engine.dagger.svc.cluster.local:1234"
      }
      env {
        name  = "PORT"
        value = "8081"
      }
      env {
        name  = "HOME"
        value = "/home/dev"
      }
      env {
        name = "GITHUB_APP_ID"
        value_from {
          secret_key_ref {
            name     = "github-app-auth"
            key      = "app-id"
            optional = true
          }
        }
      }
      env {
        name = "GITHUB_APP_PRIVATE_KEY"
        value_from {
          secret_key_ref {
            name     = "github-app-auth"
            key      = "private-key"
            optional = true
          }
        }
      }
      env {
        name = "HARBOR_USERNAME"
        value_from {
          secret_key_ref {
            name     = "harbor-auth"
            key      = "name"
            optional = true
          }
        }
      }
      env {
        name = "HARBOR_PASSWORD"
        value_from {
          secret_key_ref {
            name     = "harbor-auth"
            key      = "secret"
            optional = true
          }
        }
      }

      volume_mount {
        mount_path = "/home/dev"
        name       = "home"
        read_only  = false
      }
      volume_mount {
        mount_path = "/var/run/buildkit"
        name       = "varrundagger"
        read_only  = false
      }
    }

    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata.0.name
        read_only  = false
      }
    }
    volume {
      name = "varrundagger"
      host_path {
        path = "/var/run/dagger"
      }
    }
  }
}

# ── k8s Services + Emissary Mappings ───────────────────────────

resource "kubernetes_service_v1" "services" {
  for_each = local.services

  metadata {
    name      = "${lower(data.coder_workspace.me.name)}-${each.key}"
    namespace = local.namespace
  }
  spec {
    selector = {
      "m8a.io/workspace" = lower(data.coder_workspace.me.name)
    }
    port {
      port        = each.value.port
      target_port = each.value.port
    }
  }
}

resource "kubernetes_manifest" "ingress_mapping" {
  for_each = local.services

  manifest = {
    apiVersion = "getambassador.io/v3alpha1"
    kind       = "Mapping"
    metadata = {
      name      = "${lower(data.coder_workspace.me.name)}-${each.key}-mapping"
      namespace = local.namespace
      labels = {
        "hostname" = "m8a-io-wildcard-host"
      }
    }
    spec = {
      hostname      = "${lower(data.coder_workspace.me.name)}-${each.key}.m8a.dev"
      prefix        = "/"
      service       = "${lower(data.coder_workspace.me.name)}-${each.key}:${each.value.port}"
      resolver      = "endpoint"
      allow_upgrade = ["websocket"]
    }
  }
}
