# ---------- Stage 1: Build ----------
FROM gradle:9.2.0-jdk25 AS build
WORKDIR /home/gradle/project

# Gradle-Cache außerhalb des VOLUME /home/gradle/.gradle, sonst verwirft Docker ihn nach jedem RUN
ENV GRADLE_USER_HOME=/home/gradle/cache

# Nur Build-Dateien kopieren: dieser Layer bleibt gecacht, solange sich die Dependencies nicht ändern
COPY --chown=gradle:gradle build.gradle settings.gradle ./
RUN gradle downloadDependencies --no-daemon --no-configuration-cache -q

# Quellcode kopieren und das ausführbare JAR bauen
COPY --chown=gradle:gradle src ./src
RUN gradle bootJar --no-daemon -x test

# ---------- Stage 2: Runtime ----------
FROM eclipse-temurin:25-jre-alpine
WORKDIR /app

RUN addgroup -S app && adduser -S app -G app

COPY --from=build --chown=app:app /home/gradle/project/build/libs/*.jar app.jar

USER app
EXPOSE 8080

ENTRYPOINT ["java", "-jar", "app.jar"]
