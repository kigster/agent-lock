# frozen_string_literal: true

# Adds the alert styles to the core stylesheets of every page.
def stylesheets
  super + %w[css/alerts.css]
end
