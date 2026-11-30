resource "aws_cloudfront_function" "strip_cards_prefix" {
  name    = "${var.name}-strip-cards-prefix"
  runtime = "cloudfront-js-2.0"
  publish = true

  code = <<-JS
    function handler(event) {
      var request = event.request;
      request.uri = request.uri.replace(/^\/cards/, '');
      return request;
    }
  JS
}
