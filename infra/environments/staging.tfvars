environment = "staging"

# Autoscaling bounds. Staging stays cheap: one task of each service, small burst headroom.
api_min_tasks    = 1
api_max_tasks    = 2
worker_min_tasks = 1
worker_max_tasks = 3

enable_waf     = false
enable_grafana = false
