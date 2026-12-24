resource "aws_acm_certificate" "this" {
  region            = "us-east-1" 
  domain_name       = var.domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "validation" {
  for_each = {
    for o in aws_acm_certificate.this.domain_validation_options : o.domain_name => o
  }
  zone_id = var.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  records = [each.value.resource_record_value]
  ttl     = 60
}

resource "aws_acm_certificate_validation" "this" {
  region                  = "us-east-1"
  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for r in aws_route53_record.validation : r.fqdn]
}

data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

# 랭킹·차트용 캐시 정책. 보관 시간은 웹이 보내는 Cache-Control을 따른다(infrapilot/dashboard/main.py의 CACHE).
resource "aws_cloudfront_cache_policy" "public_read" {
  name    = "infrapilot-public-read"
  comment = "Cache only when origin sends Cache-Control"

  min_ttl     = 0
  default_ttl = 0    # Cache-Control이 없는 응답은 저장하지 않음
  max_ttl     = 3600 # 웹이 실수로 길게 보내도 최대 1시간

  # 캐시 키: 여기 적은 값이 다르면 다른 저장본으로 취급
  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_gzip   = true
    enable_accept_encoding_brotli = true

    cookies_config {
      cookie_behavior = "none"
    }

    # Ingress가 Host로 라우팅한다. Host를 키에 넣지 않으면 *.cloudfront.net 주소로 온 요청의 404가
    # 저장돼 pickboard.site 사용자에게 나갈 수 있다.
    headers_config {
      header_behavior = "whitelist"
      headers {
        items = ["Host"]
      }
    }

    # 응답을 바꾸는 쿼리는 랭킹의 limit뿐. 나머지는 무시해 아무 쿼리나 붙여 캐시를 우회하지 못하게 한다.
    query_strings_config {
      query_string_behavior = "whitelist"
      query_strings {
        items = ["limit"]
      }
    }
  }
}

data "aws_cloudfront_origin_request_policy" "all_viewer" {
  name = "Managed-AllViewerAndCloudFrontHeaders-2022-06"
}

resource "aws_cloudfront_distribution" "this" {
  enabled         = true
  is_ipv6_enabled = true
  aliases         = [var.domain_name]
  price_class     = "PriceClass_200"

  origin {
    origin_id   = "k3s"
    domain_name = var.origin_domain
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id         = "k3s"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
    compress                 = true
  }

  # 모두에게 같은 응답만 캐시. 나머지(투표·댓글·검색 등)는 위 default_cache_behavior대로 매번 노드로 간다.
  dynamic "ordered_cache_behavior" {
    for_each = ["/", "/api/rankings/*", "/api/chart/*"]
    content {
      path_pattern             = ordered_cache_behavior.value
      target_origin_id         = "k3s"
      viewer_protocol_policy   = "redirect-to-https"
      allowed_methods          = ["GET", "HEAD"]
      cached_methods           = ["GET", "HEAD"]
      cache_policy_id          = aws_cloudfront_cache_policy.public_read.id
      origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
      compress                 = true
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.this.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}
