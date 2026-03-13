variable "backend_image_uri" {
  description = "ECR image URI for backend"
  type        = string
}

variable "backend_desired_count" {
  description = "Number of backend tasks"
  type        = number
  default     = 1
}
