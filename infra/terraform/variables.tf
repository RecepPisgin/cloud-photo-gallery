variable "project" {
  description = "Short project name used in resource names."
  type        = string
  default     = "photogallery"
}

variable "azure_location" {
  description = "Azure region for all Azure resources."
  type        = string
  default     = "swedencentral"
}

variable "aws_region" {
  description = "AWS region for all AWS resources."
  type        = string
  default     = "eu-north-1"
}

variable "api_image" {
  description = "Initial container image for the API. The deploy workflow replaces it with the image built from app/api."
  type        = string
  default     = "mcr.microsoft.com/k8se/quickstart:latest"
}
