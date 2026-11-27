# Healthchecks
locals {
  project     = lower(trimspace(coalesce(var.project_id, var.project)))
  type        = lower(trimspace(coalesce(var.type, "external")))
  region      = lower(trimspace(coalesce(var.region, "global")))
  is_regional = local.region != "global" ? true : false
  is_global   = !local.is_regional
  health_checks = { for k, v in var.health_checks : k =>
    merge(v, {
      project     = coalesce(v.project_id, local.project)
      region      = coalesce(v.region, local.region)
      name        = coalesce(v.name, var.name_prefix != null ? "${var.name_prefix}-${k}" : k)
      description = trimspace(coalesce(v.description, "Managed by Terraform"))
      logging     = coalesce(v.logging, var.logging, false)
    })
  }
}
module "healthchecks" {
  source              = "../modules/healthcheck"
  for_each            = { for k, v in local.health_checks : k => v }
  project             = each.value.project
  name                = each.value.name
  description         = each.value.description
  region              = each.value.region == "global" ? null : each.value.region
  host                = each.value.host
  port                = each.value.port
  protocol            = each.value.protocol
  request_path        = each.value.request_path
  response            = each.value.response
  interval            = each.value.interval
  timeout             = each.value.timeout
  healthy_threshold   = each.value.healthy_threshold
  unhealthy_threshold = each.value.unhealthy_threshold
  logging             = each.value.logging
  legacy              = each.value.legacy
}

# Start walking through backends
locals {
  _backends = { for backend_key, backend in var.backends :
    backend_key => merge(backend, {
      project                  = coalesce(backend.project, local.project)
      host_project             = coalesce(backend.host_project, var.host_project_id, var.host_project, local.project)
      proxy                    = var.proxy
      region                   = try(coalesce(backend.region, var.region), null)
      name                     = coalesce(backend.name, var.name_prefix != null ? "${var.name_prefix}-${backend_key}" : backend_key)
      protocol                 = try(coalesce(backend.protocol, var.backend_protocol), null)
      existing_security_policy = try(coalesce(backend.existing_security_policy, var.existing_security_policy), null)
      security_policy          = try(coalesce(backend.security_policy, var.security_policy), null)
      instance_groups = [for instance_group in coalesce(backend.instance_groups, []) :
        merge(instance_group, {
          project = coalesce(instance_group.project, backend.project, local.project)
        })
      ]
    })
  }
}

# Network Endpoint Groups
locals {
  negs = flatten(concat(
    [for backend_key, backend in local._backends :
      # Explicit NEGs defined by objects
      [for neg_key, neg in coalesce(lookup(backend, "negs", null), {}) :
        merge(neg, {
          neg_key      = neg_key
          project      = backend.project
          host_project = backend.host_project
          name         = coalesce(neg.name, neg_key)
          network      = try(coalesce(neg.network, backend.network, var.network), null)
          subnetwork   = try(coalesce(neg.subnetwork, backend.subnetwork, var.subnetwork), null)
          default_port = try(coalesce(lookup(neg, "default_port", null), lookup(neg, "port", null), backend.port), null)
          backend_key  = backend_key
          endpoints = concat(
            # Explicit Endpoints
            [for endpoint in coalesce(lookup(neg, "endpoints", null), []) :
              {
                ip_address = try(coalesce(lookup(endpoint, "ip_address", null), lookup(neg, "ip_address", null)), null)
                fqdn       = try(coalesce(lookup(endpoint, "fqdn", null), lookup(neg, "fqdn", null)), null)
                instance   = lookup(endpoint, "instance", null)
              }
            ],
            # Implicit Endpoints derived from the NEG object
            length(compact([for _ in ["ip_address", "fqdn", "instance"] : lookup(neg, _, null)])) > 0 ? [
              {
                ip_address = neg.ip_address
                fqdn       = neg.fqdn
                instance   = neg.instance
              }
            ] : []
          )
        })
      ]
    ],
    # Implicit NEG using IP address, FQDN, PSC, or Serverless target
    [for backend_key, backend in local._backends :
      {
        project           = backend.project
        host_project      = backend.host_project
        name              = backend.name
        network           = try(coalesce(backend.network, var.network), null)
        subnetwork        = try(coalesce(backend.subnetwork, var.subnetwork), null)
        default_port      = backend.port
        psc_target        = backend.psc_target
        cloud_run_service = backend.cloud_run_service
        region            = backend.region
        zone              = null
        backend_key       = backend_key
        neg_key           = 0
        endpoints = [
          {
            ip_address = backend.ip_address
            fqdn       = backend.fqdn
            port       = backend.port
          }
        ]
      } if length(compact([for _ in ["ip_address", "fqdn", "psc_target", "cloud_run_service"] : lookup(backend, _, null)])) > 0
    ]
  ))
}
module "negs" {
  source            = "../modules/neg"
  for_each          = { for neg_key, neg in local.negs : "${neg.backend_key}/${neg.neg_key}" => neg }
  project           = each.value.project
  host_project      = each.value.host_project
  name              = each.value.name
  region            = each.value.region
  zone              = each.value.zone
  network           = each.value.network
  subnetwork        = each.value.subnetwork
  default_port      = each.value.default_port
  psc_target        = each.value.psc_target
  cloud_run_service = each.value.cloud_run_service
  endpoints         = each.value.endpoints
}

# Cloud Armor Security Policies
locals {
  security_policies = { for k, v in var.security_policies : k =>
    merge(v, {
      project_id   = coalesce(v.project_id, var.project_id)
      name         = coalesce(v.name, var.name_prefix != null ? "${var.name_prefix}-${k}" : k)
      description  = v.description
      layer_7_ddos = coalesce(v.layer_7_ddos, false)
      rules        = [for rule in lookup(v, "rules", []) : rule]
    })
  }
}
module "cloudarmor" {
  source       = "../modules/cloudarmor"
  for_each     = { for k, v in local.security_policies : k => v }
  project_id   = each.value.project_id
  name         = each.value.name
  description  = each.value.description
  layer_7_ddos = each.value.layer_7_ddos
  rules        = each.value.rules
}

locals {
  backends = { for backend_key, backend in local._backends : backend_key =>
    merge(backend, {
      name        = coalesce(backend.name, backend_key)
      description = trimspace(coalesce(backend.description, "Managed by Terraform"))
      type        = local.type
      name_prefix = var.name_prefix
      groups = concat(coalescelist(
        backend.groups,
        [for neg in local.negs : module.negs["${neg.backend_key}/${neg.neg_key}"].self_link if neg.backend_key == backend_key],
        [for instance_group in backend.instance_groups :
          "projects/${instance_group.project}/zones/${instance_group.zone}/instanceGroups/${instance_group.name}"
        ]
      ))
      timeout = try(coalesce(backend.timeout, var.backend_timeout), null)
      security_policy = one(coalescelist(
        [backend.security_policy],
        [backend.existing_security_policy],
        [for sp_key, sp in local.security_policies : module.cloudarmor[backend.security_policy].self_link if backend.security_policy == sp_key]
      ))
      session_affinity            = try(coalesce(backend.session_affinity, var.session_affinity), null)
      locality_lb_policy          = try(coalesce(backend.locality_lb_policy, var.locality_lb_policy), null)
      ip_address_selection_policy = try(coalesce(backend.ip_address_selection_policy, var.backend_ip_address_selection_policy), null)
      is_ig                       = length(backend.instance_groups) > 0 ? true : false
      classic                     = coalesce(backend.classic, var.classic)
      health_checks               = [for hc in keys(local.health_checks) : module.healthchecks[hc].self_link if hc == backend.health_check]
      negs                        = backend.negs
      network                     = try(coalesce(backend.network, var.network), null)
      subnetwork                  = try(coalesce(backend.subnetwork, var.subnetwork), null)
      logging                     = try(coalesce(backend.logging, var.logging), null)
    })
  }
  named_ports = flatten([
    for backend_key, backend in local.backends : [
      for instance_group in backend.instance_groups :
      {
        project = coalesce(lookup(instance_group, "project", null), backend.project)
        name    = coalesce(backend.port_name, "${backend.name}-${backend.port}")
        port    = coalesce(backend.port, 443)
        group   = instance_group.name
        zone    = instance_group.zone
      }
    ]
  ])
}

# Add Named ports to any existing Instance Groups
resource "google_compute_instance_group_named_port" "default" {
  for_each = { for i, v in local.named_ports : "${v.zone}/${v.group}/${v.name}" => v }
  project  = each.value.project
  group    = each.value.group
  name     = each.value.name
  port     = each.value.port
  zone     = each.value.zone
}

# Backend Services, Buckets, and Network Endpoint Groups
module "backends" {
  source                       = "../modules/lb-backend"
  for_each                     = { for k, v in local.backends : k => v }
  project_id                   = each.value.project
  host_project_id              = each.value.host_project
  region                       = each.value.region
  type                         = each.value.type
  proxy                        = each.value.proxy
  name                         = each.value.name
  description                  = each.value.description
  port                         = each.value.port
  protocol                     = each.value.protocol
  network                      = each.value.network
  subnetwork                   = each.value.subnetwork
  groups                       = each.value.groups
  cdn                          = each.value.cdn
  security_policy              = each.value.security_policy
  timeout                      = each.value.timeout
  session_affinity             = each.value.session_affinity
  locality_lb_policy           = each.value.locality_lb_policy
  logging                      = each.value.logging
  classic                      = each.value.classic
  health_checks                = each.value.health_checks
  balancing_mode               = each.value.balancing_mode
  capacity_scaler              = each.value.capacity_scaler
  max_utilization              = each.value.max_utilization
  max_rate                     = each.value.max_rate
  max_rate_per_instance        = each.value.max_rate_per_instance
  max_rate_per_endpoint        = each.value.max_rate_per_endpoint
  max_connections              = each.value.max_connections
  max_connections_per_instance = each.value.max_connections_per_instance
  max_connections_per_endpoint = each.value.max_connections_per_endpoint
  depends_on                   = [google_compute_instance_group_named_port.default]
}

locals {
  backend_keys = keys(module.backends)
  frontends = { for k, v in var.frontends : k =>
    merge(v, {
      name                   = k == "default" ? coalesce(var.name_prefix, v.name, k) : coalesce(v.name, k)
      project_id             = coalesce(v.project_id, var.project_id)
      host_project_id        = try(coalesce(v.host_project_id, var.host_project_id), null)
      region                 = try(coalesce(v.region, var.region), null)
      type                   = local.type
      name_prefix            = k == "default" ? null : var.name_prefix
      redirect_http_to_https = try(coalesce(v.redirect_http_to_https, var.redirect_http_to_https), null)
      existing_ssl_certs     = v.existing_ssl_certs
      global_access          = try(coalesce(v.global_access, var.global_access), null)
      default_service        = v.default_service != null ? module.backends[v.default_service].name : length(local.backends) > 0 ? module.backends[keys(local.backends)[0]].name : "default"
      classic                = try(coalesce(v.classic, var.classic), null)
      existing_ssl_policy    = try(coalesce(v.existing_ssl_policy, var.existing_ssl_policy), null)
      ssl_certs = [for cert_key, cert in coalesce(v.ssl_certs, {}) :
        merge(cert, {
          name = coalesce(cert.name, var.name_prefix != null ? "${var.name_prefix}-${cert_key}" : cert_key)
        })
      ]
      routing_rules = [
        for rule_key, rule in v.routing_rules :
        merge(rule, {
          name = coalesce(rule.name, rule_key)
          backend = coalesce(
            rule.backend != null && contains(local.backend_keys, rule.backend) ? module.backends[rule.backend].name : null,
            rule_key != null && contains(local.backend_keys, rule_key) ? module.backends[rule_key].name : null,
          )
          path_rules = concat(
            [
              for _ in [true] :
              {
                paths = [rule.path],
                backend = coalesce(
                  rule.backend != null && contains(local.backend_keys, rule.backend) ? module.backends[rule.backend].name : null,
                  rule_key != null && contains(local.backend_keys, rule_key) ? module.backends[rule_key].name : null,
                )
              } if rule.path != null
            ],
            [
              for path in rule.paths :
              {
                paths = [path],
                backend = coalesce(
                  rule.backend != null && contains(local.backend_keys, rule.backend) ? module.backends[rule.backend].name : null,
                  rule_key != null && contains(local.backend_keys, rule_key) ? module.backends[rule_key].name : null,
                )
              }
            ],
            [
              for path_rule_key, path_rule in rule.path_rules :
              {
                paths = path_rule.paths
                backend = coalesce(
                  path_rule_key != null && contains(local.backend_keys, path_rule_key) ? module.backends[path_rule_key].name : null,
                  path_rule.backend != null && contains(local.backend_keys, path_rule.backend) ? module.backends[path_rule.backend].name : null,
                )
              }
            ],
          )
        })
      ]
      network    = try(coalesce(v.network, var.network), null)
      subnetwork = try(coalesce(v.subnetwork, var.subnetwork), null)
    })
  }
}

# Frontends (Forwarding Rules, Target Proxies, URL maps, etc)
module "frontends" {
  source                    = "../modules/lb-frontend"
  for_each                  = { for k, v in local.frontends : k => v }
  project_id                = each.value.project_id
  host_project_id           = each.value.host_project_id
  region                    = each.value.region
  type                      = each.value.type
  name_prefix               = each.value.name_prefix
  name                      = each.value.name
  description               = each.value.description
  network                   = each.value.network
  subnetwork                = each.value.subnetwork
  create_static_ip          = each.value.create_static_ip
  ip_address                = each.value.ip_address
  ip_address_name           = each.value.ip_address_name
  ip_address_description    = each.value.ip_address_description
  ipv4_address_name         = each.value.ipv4_address_name
  ipv6_address_name         = each.value.ipv6_address_name
  forwarding_rule_name      = each.value.forwarding_rule_name
  ipv4_forwarding_rule_name = each.value.ipv4_forwarding_rule_name
  ipv6_forwarding_rule_name = each.value.ipv6_forwarding_rule_name
  redirect_http_to_https    = each.value.redirect_http_to_https
  global_access             = each.value.global_access
  default_service           = each.value.default_service
  routing_rules             = each.value.routing_rules
  psc                       = each.value.psc
  ssl_policy                = each.value.ssl_policy
  existing_ssl_policy       = each.value.existing_ssl_policy
  classic                   = each.value.classic
  ssl_certs                 = each.value.ssl_certs
  existing_ssl_certs        = each.value.existing_ssl_certs
  depends_on                = [module.backends]
}

