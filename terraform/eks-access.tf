resource "aws_eks_access_entry" "github_actions" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_iam_role.github_actions.arn

  type = "STANDARD"

  kubernetes_groups = [
    "github-actions-deployers"
  ]
}
