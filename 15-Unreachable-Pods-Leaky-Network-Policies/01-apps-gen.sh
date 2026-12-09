#!/usr/bin/env bash
set -euo pipefail

NS=$1

cat <<YO
apiVersion: apps/v1
kind: Deployment
metadata:
  name: db
  namespace: $NS
  labels: {app: db}
spec:
  replicas: 1
  selector: {matchLabels: {app: db}}
  template:
    metadata: {labels: {app: db}}
    spec:
      containers:
        - name: db
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo db-ok > /www/index.html && exec httpd -f -p 3306 -h /www"]
          ports:
            - name: http
              containerPort: 3306
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: db-svc
  namespace: $NS
spec:
  selector: {app: db}
  ports: [{name: http, port: 3306, targetPort: 3306, protocol: TCP}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  namespace: $NS
  labels: {app: api}
spec:
  replicas: 1
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
        - name: api
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo api-ok > /www/index.html && exec httpd -f -p 80 -h /www"]
          ports:
            - name: http
              containerPort: 80
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: api-svc
  namespace: $NS
spec:
  selector: {app: api}
  ports: [{name: http, port: 80, targetPort: 80, protocol: TCP}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: frontend
  namespace: $NS
  labels: {app: frontend}
spec:
  replicas: 1
  selector: {matchLabels: {app: frontend}}
  template:
    metadata: {labels: {app: frontend}}
    spec:
      containers:
        - name: frontend
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo frontend-ok > /www/index.html && exec httpd -f -p 8080 -h /www"]
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: frontend-svc
  namespace: $NS
spec:
  selector: {app: frontend}
  ports: [{name: http, port: 80, targetPort: 8080, protocol: TCP}]
YO
