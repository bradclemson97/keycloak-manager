FROM maven:3.9-eclipse-temurin-17 AS build
WORKDIR /app
COPY pom.xml .
RUN mvn dependency:go-offline -B -q
COPY src ./src
RUN mvn package -DskipTests -B -q

# Java 21 runtime: the Java 17 bytecode runs unchanged, and unlike 17-jre-alpine this
# image is published for both amd64 (EC2) and arm64 (Apple Silicon, Graviton)
FROM eclipse-temurin:21-jre-alpine
# Pick up Alpine security fixes published since the base image was built, and add an
# unprivileged user to run the service (no shell login, no home directory contents)
RUN apk upgrade --no-cache \
 && addgroup -S -g 10001 app \
 && adduser -S -D -H -u 10001 -G app -s /sbin/nologin app
WORKDIR /app
COPY --from=build /app/target/*.jar app.jar
USER 10001:10001
EXPOSE 8210
ENTRYPOINT ["java", "-jar", "app.jar"]
