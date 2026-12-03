environment = "production"

# Autoscaling bounds. Two tasks of each service keep one running through a zone loss.
api_min_tasks    = 2
api_max_tasks    = 8
worker_min_tasks = 2
worker_max_tasks = 10

enable_waf     = true
waf_rate_limit = 2000
enable_grafana = true
