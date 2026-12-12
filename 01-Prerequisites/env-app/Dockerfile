FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "printf '%s\\n' \"$MESSAGE\" > /www/index.html && echo 'notes-app started' && echo 'App is running on port 3000' && exec httpd -f -p 3000 -h /www"]